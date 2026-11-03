import Darwin
import Foundation

/// Where the app listens: `~/Library/Application Support/Vigil/vigil.sock`.
public enum CLISocket {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vigil/vigil.sock")
    }

    static let maxLine = 64 * 1024

    /// The connected peer's uid, from `getpeereid` (LOCAL_PEERCRED).
    static func peerUID(_ fd: Int32) -> uid_t? {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }

    static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    static func connect(_ fd: Int32, _ address: sockaddr_un) -> Int32 {
        var address = address
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func setTimeouts(_ fd: Int32, seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Reads up to the first newline (or EOF); nil on error, timeout or an oversized line.
    static func readLine(_ fd: Int32) -> Data? {
        var timedOut = false
        return readLine(fd, timedOut: &timedOut)
    }

    /// `timedOut` is set when the receive timeout expired, as opposed to the peer closing.
    static func readLine(_ fd: Int32, timedOut: inout Bool) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maxLine {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                timedOut = errno == EAGAIN || errno == EWOULDBLOCK
                return nil
            }
            if count == 0 { return data.isEmpty ? nil : data }
            if let newline = buffer[0..<count].firstIndex(of: 0x0A) {
                data.append(contentsOf: buffer[0..<newline])
                return data.count <= maxLine ? data : nil
            }
            data.append(contentsOf: buffer[0..<count])
        }
        return nil
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }
}

public enum CLIServerError: Error, Equatable {
    case pathTooLong
    /// Another process is already listening (a second Vigil); the socket is left alone.
    case alreadyListening
    /// Something that isn't a socket sits at the path; it is never removed.
    case pathOccupied
    case system(String)
}

/// The app's end: one JSON line in, one JSON line out, then close. Only peers with our uid
/// are answered.
public final class CLISocketServer: @unchecked Sendable {
    public typealias Handler = @Sendable (CLIRequest) async -> CLIResponse

    private let url: URL
    private let allowedUID: uid_t
    private let handler: Handler
    private let queue = DispatchQueue(label: "com.leon.vigil.cli", attributes: .concurrent)
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?

    /// `allowedUID` is the current user by default; tests pass another to exercise the check.
    public init(socketURL: URL = CLISocket.defaultURL, allowedUID: uid_t = getuid(), handler: @escaping Handler) {
        self.url = socketURL
        self.allowedUID = allowedUID
        self.handler = handler
    }

    deinit { stop() }

    public func start() throws {
        let path = url.path
        guard let address = CLISocket.address(path) else { throw CLIServerError.pathTooLong }
        // A peer that hangs up early must not kill the app; writes then just fail.
        signal(SIGPIPE, SIG_IGN)
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(folder.path, 0o700)
        try clearStaleSocket(path, address)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CLIServerError.system("socket: \(errno)") }
        var bound = address
        // No umask change: it is process-wide. The 0700 folder covers the moment before chmod.
        let result = withUnsafePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            let code = errno
            close(fd)
            throw CLIServerError.system("bind: \(code)")
        }
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw CLIServerError.system("listen: \(code)")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll(fd) }
        source.setCancelHandler { close(fd) }
        lock.withLock {
            listenFD = fd
            self.source = source
        }
        source.resume()
    }

    /// Stops listening and removes the socket file.
    public func stop() {
        let (source, fd) = lock.withLock { () -> (DispatchSourceRead?, Int32) in
            let pair = (self.source, listenFD)
            self.source = nil
            listenFD = -1
            return pair
        }
        guard let source, fd >= 0 else { return }
        source.cancel()
        unlink(url.path)
    }

    /// A leftover socket nobody listens on is removed; a live one or a non-socket is refused.
    private func clearStaleSocket(_ path: String, _ address: sockaddr_un) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFSOCK else { throw CLIServerError.pathOccupied }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(probe) }
        if CLISocket.connect(probe, address) == 0 { throw CLIServerError.alreadyListening }
        unlink(path)
    }

    private func acceptAll(_ listenFD: Int32) {
        while true {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            queue.async { [weak self] in self?.serve(client) }
        }
    }

    private func serve(_ fd: Int32) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        CLISocket.setTimeouts(fd, seconds: 5)
        guard CLISocket.peerUID(fd) == allowedUID else {
            close(fd)
            return
        }
        guard let line = CLISocket.readLine(fd), let request = try? CLIJSON.decoder.decode(CLIRequest.self, from: line) else {
            reply(CLIResponse(error: "Bad request"), to: fd)
            return
        }
        Task {
            let response = await handler(request)
            self.reply(response, to: fd)
        }
    }

    private func reply(_ response: CLIResponse, to fd: Int32) {
        var data = (try? CLIJSON.encoder().encode(response)) ?? Data("{\"error\":\"Encoding failed\"}".utf8)
        data.append(0x0A)
        _ = CLISocket.writeAll(fd, data)
        close(fd)
    }
}

public enum CLIClientError: Error, Equatable {
    /// No socket, or nobody listening: Vigil isn't running.
    case notRunning
    /// Connected, but the app closed without answering (for example, a uid mismatch).
    case refused
    case failed(String)
}

/// The CLI's end of the socket.
public struct CLISocketClient: Sendable {
    public let socketURL: URL
    public let timeoutSeconds: Int

    public init(socketURL: URL = CLISocket.defaultURL, timeoutSeconds: Int = 10) {
        self.socketURL = socketURL
        self.timeoutSeconds = timeoutSeconds
    }

    func responseTimeout(for request: CLIRequest) -> Int {
        request.command == .reset ? 15 * 60 : timeoutSeconds
    }

    public func send(_ request: CLIRequest) throws -> CLIResponse {
        guard let address = CLISocket.address(socketURL.path) else { throw CLIClientError.failed("Socket path too long") }
        signal(SIGPIPE, SIG_IGN)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CLIClientError.failed("socket: \(errno)") }
        defer { close(fd) }
        guard CLISocket.connect(fd, address) == 0 else {
            if errno == ENOENT || errno == ECONNREFUSED { throw CLIClientError.notRunning }
            throw CLIClientError.failed("connect: \(errno)")
        }
        CLISocket.setTimeouts(fd, seconds: responseTimeout(for: request))
        // Only answer to a server run by the same user.
        guard CLISocket.peerUID(fd) == getuid() else { throw CLIClientError.refused }
        var data = try CLIJSON.encoder().encode(request)
        data.append(0x0A)
        guard CLISocket.writeAll(fd, data) else { throw CLIClientError.refused }
        var timedOut = false
        guard let line = CLISocket.readLine(fd, timedOut: &timedOut) else {
            // A stalled app (main thread busy) is not a refusal; a close without an answer is.
            throw timedOut ? CLIClientError.failed("Vigil didn't answer in time") : CLIClientError.refused
        }
        guard let response = try? CLIJSON.decoder.decode(CLIResponse.self, from: line) else {
            throw CLIClientError.failed("Unreadable response")
        }
        return response
    }
}
