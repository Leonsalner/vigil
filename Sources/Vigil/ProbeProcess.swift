import CryptoKit
import Darwin
import Foundation

/// One owned NDJSON child process: flock, posix_spawn into its own process group with a private
/// temporary cwd/TMPDIR, bounded line reads, and group-wide termination with exact-pid reaping.
/// Protocol logic and error vocabulary belong to the caller.
final class ProbeProcess: @unchecked Sendable {
    enum Failure: Error, Equatable {
        case busy
        case cancelled
        case childExited
        case ioFailure
        case oversize
        case writeTimedOut
    }

    struct Limits: Sendable {
        var maxLineBytes = 1_024 * 1_024
        var maxStdoutBytes = 4 * 1_024 * 1_024
        /// Upper bound on stderr bytes consumed per drain call; nil drains until the pipe is empty.
        var maxStderrDrainBytes: Int? = nil
    }

    private let temporaryRoot: URL
    private let limits: Limits
    private let stateLock = NSLock()
    private let lifecycleLock = NSLock()
    private var cancelled = false
    private var preempted = false
    private(set) var pid: pid_t = 0
    private var stdinFD: Int32 = -1
    private var stdoutFD: Int32 = -1
    private var stderrFD: Int32 = -1
    private var lockFD: Int32 = -1
    private var temporaryDirectory: URL?
    private var stdoutBuffer = Data()
    private var totalStdout = 0

    init(temporaryRoot: URL, limits: Limits = Limits()) {
        self.temporaryRoot = temporaryRoot
        self.limits = limits
    }

    var isCancelled: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return cancelled
    }

    func markCancelled() {
        stateLock.lock(); cancelled = true; stateLock.unlock()
    }

    func throwIfCancelled() throws {
        if isCancelled { throw Failure.cancelled }
    }

    // MARK: Lock

    static func lockName(prefix: String, canonicalPath: String) -> String {
        let digest = SHA256.hash(data: Data(canonicalPath.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(prefix)-\(digest).lock"
    }

    func acquireLock(directory: URL, name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(name)
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.busy }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw Failure.busy }
        lockFD = fd
    }

    func releaseLock() {
        if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
    }

    // MARK: Spawn

    /// `environment` receives the private temporary directory, which is also the child's cwd.
    func spawn(executable: URL, arguments: [String], environment: (URL) -> [String]) throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        try throwIfCancelled()

        let dir: URL
        do { dir = try makeTemporaryDirectory() } catch { throw Failure.ioFailure }
        temporaryDirectory = dir
        var input = [Int32](repeating: -1, count: 2)
        var output = [Int32](repeating: -1, count: 2)
        var errors = [Int32](repeating: -1, count: 2)
        do {
            guard pipe(&input) == 0, pipe(&output) == 0, pipe(&errors) == 0 else {
                throw Failure.ioFailure
            }
            for fd in [input[1], output[0], errors[0]] {
                let flags = fcntl(fd, F_GETFL)
                guard flags >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                      fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw Failure.ioFailure }
            }
            _ = fcntl(input[1], F_SETNOSIGPIPE, 1)

            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_adddup2(&actions, input[0], STDIN_FILENO)
            posix_spawn_file_actions_adddup2(&actions, output[1], STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&actions, errors[1], STDERR_FILENO)
            posix_spawn_file_actions_addclose(&actions, input[1])
            posix_spawn_file_actions_addclose(&actions, output[0])
            posix_spawn_file_actions_addclose(&actions, errors[0])
            posix_spawn_file_actions_addchdir_np(&actions, dir.path)

            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            var defaults = sigset_t(); sigemptyset(&defaults)
            for signalNumber in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { sigaddset(&defaults, signalNumber) }
            var mask = sigset_t(); sigemptyset(&mask)
            posix_spawnattr_setsigdefault(&attributes, &defaults)
            posix_spawnattr_setsigmask(&attributes, &mask)
            posix_spawnattr_setpgroup(&attributes, 0)
            let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
            posix_spawnattr_setflags(&attributes, flags)

            let argv = [executable.path] + arguments
            let env = environment(dir)
            var childPID: pid_t = 0
            stateLock.lock()
            if cancelled {
                stateLock.unlock()
                throw Failure.cancelled
            }
            let result = withCStringArray(argv) { argvPointer in
                withCStringArray(env) { environmentPointer in
                    posix_spawn(&childPID, executable.path, &actions, &attributes, argvPointer, environmentPointer)
                }
            }
            if result == 0 {
                pid = childPID; stdinFD = input[1]; stdoutFD = output[0]; stderrFD = errors[0]
            }
            stateLock.unlock()
            close(input[0]); input[0] = -1
            close(output[1]); output[1] = -1
            close(errors[1]); errors[1] = -1
            guard result == 0 else { throw Failure.childExited }
            input[1] = -1; output[0] = -1; errors[0] = -1
        } catch {
            for fd in input + output + errors where fd >= 0 { close(fd) }
            removeTemporaryDirectory()
            throw error
        }
    }

    // MARK: I/O

    /// Returns the next complete non-empty line, or nil when none is buffered yet. Reads until a
    /// line is buffered, the pipe is empty or EOF, so a long frame is never left half-read.
    func nextLine() throws -> Data? {
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while !stdoutBuffer.contains(0x0a) {
            let count = read(stdoutFD, &bytes, bytes.count)
            if count > 0 {
                totalStdout += count
                guard totalStdout <= limits.maxStdoutBytes else { throw Failure.oversize }
                stdoutBuffer.append(bytes, count: count)
                guard stdoutBuffer.count <= limits.maxLineBytes || stdoutBuffer.contains(0x0a) else { throw Failure.oversize }
                continue
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && errno != EAGAIN { throw Failure.ioFailure }
            break
        }
        guard let newline = stdoutBuffer.firstIndex(of: 0x0a) else {
            guard stdoutBuffer.count <= limits.maxLineBytes else { throw Failure.oversize }
            return nil
        }
        let line = stdoutBuffer.prefix(upTo: newline)
        stdoutBuffer.removeSubrange(...newline)
        guard !line.isEmpty else { return try nextLine() }
        guard line.count <= limits.maxLineBytes else { throw Failure.oversize }
        return Data(line)
    }

    /// A bounded JSON document, including an unterminated EOF tail; existing NDJSON callers
    /// continue to use nextLine(). The caller waits for the leader's exit status as well.
    func documentAtEOF() throws -> Data? {
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(stdoutFD, &bytes, bytes.count)
            if count > 0 {
                totalStdout += count
                stdoutBuffer.append(bytes, count: count)
                guard totalStdout <= limits.maxStdoutBytes, stdoutBuffer.count <= limits.maxLineBytes else { throw Failure.oversize }
            } else if count == 0 { return stdoutBuffer }
            else if errno == EINTR { continue }
            else if errno == EAGAIN { return nil }
            else { throw Failure.ioFailure }
        }
    }

    /// Waits for both streams to close and the leader to exit, without keeping any output.
    func waitDiscardingOutput(until deadline: ContinuousClock.Instant) throws -> Int32? {
        var scratch = [UInt8](repeating: 0, count: 16_384)
        var stdoutEOF = false, stderrEOF = false
        while ContinuousClock.now < deadline {
            try throwIfCancelled()
            // Read each pipe at most once per turn so continuous output can't starve the
            // other stream or delay cancellation and deadline checks.
            let stdoutCount = stdoutEOF ? 0 : try discard(from: stdoutFD, into: &scratch)
            let stderrCount = stderrEOF ? 0 : try discard(from: stderrFD, into: &scratch)
            stdoutEOF = stdoutCount == 0
            stderrEOF = stderrCount == 0
            if stdoutEOF, stderrEOF, let status = exitCode { return status }
            if stdoutCount <= 0, stderrCount <= 0 { usleep(10_000) }
        }
        return nil
    }

    private func discard(from fd: Int32, into scratch: inout [UInt8]) throws -> Int {
        let count = read(fd, &scratch, scratch.count)
        guard count >= 0 || errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK else { throw Failure.ioFailure }
        return count
    }

    /// Observe without reaping: cleanup still owns group termination and exact-child reaping.
    var exitCode: Int32? {
        stateLock.lock(); let current = pid; stateLock.unlock()
        guard current > 0 else { return nil }
        var info = siginfo_t()
        guard waitid(P_PID, id_t(current), &info, WEXITED | WNOHANG | WNOWAIT) == 0, info.si_pid == current else { return nil }
        return info.si_code == CLD_EXITED ? info.si_status : -1
    }

    func drainStderr() {
        var bytes = [UInt8](repeating: 0, count: 4096)
        guard let budget = limits.maxStderrDrainBytes else {
            while read(stderrFD, &bytes, bytes.count) > 0 {}
            return
        }
        var consumed = 0
        while consumed < budget {
            let count = read(stderrFD, &bytes, min(bytes.count, budget - consumed))
            guard count > 0 else { return }
            consumed += count
        }
    }

    /// Writes one NDJSON line; nothing is written once cancelled. Without a deadline a full pipe
    /// is retried until cancellation.
    func writeLine(_ object: [String: Any], deadline: ContinuousClock.Instant? = nil) throws {
        try throwIfCancelled()
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0a)
        var offset = 0
        while offset < data.count {
            let result = data.withUnsafeBytes { pointer in
                write(stdinFD, pointer.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if result > 0 { offset += result; continue }
            if result < 0 && errno == EINTR { continue }
            if result < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                if let deadline, ContinuousClock.now >= deadline { throw Failure.writeTimedOut }
                try throwIfCancelled()
                usleep(1_000); continue
            }
            if result < 0 && errno == EPIPE { throw Failure.childExited }
            throw Failure.ioFailure
        }
    }

    /// Closes the child's stdin so it sees EOF.
    func closeInput() {
        stateLock.lock(); let input = stdinFD; stdinFD = -1; stateLock.unlock()
        if input >= 0 { close(input) }
    }

    var leaderExited: Bool { pid > 0 && !leaderUnreaped(pid: pid) }

    // MARK: Cleanup

    /// Normal cleanup: EOF, wait for a voluntary exit, TERM the group, KILL it, reap the leader.
    /// With `preemptible`, a concurrent `terminateSynchronously` cuts the EOF grace short.
    func cleanup(exitGrace: TimeInterval, termGrace: TimeInterval, preemptible: Bool = false) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        closeInput()
        stateLock.lock(); let currentPID = pid; stateLock.unlock()
        guard currentPID > 0 else { closeRemainingFDs(); removeTemporaryDirectory(); return }
        _ = waitForLeaderExitWithoutReaping(pid: currentPID, seconds: exitGrace, preemptible: preemptible)
        if signalGroup(currentPID, signal: SIGTERM) {
            waitForGroupExit(currentPID, until: ContinuousClock.now.advanced(by: .seconds(termGrace)))
            _ = signalGroup(currentPID, signal: SIGKILL)
        }
        reapLeader(currentPID)
        stateLock.lock(); pid = 0; stateLock.unlock()
        closeRemainingFDs(); removeTemporaryDirectory()
    }

    func terminateSynchronously(maximumWait: TimeInterval) {
        stateLock.lock(); cancelled = true; preempted = true; stateLock.unlock()
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        closeInput()
        stateLock.lock(); let currentPID = pid; stateLock.unlock()
        guard currentPID > 0 else { return }
        _ = signalGroup(currentPID, signal: SIGTERM)
        waitForGroupExit(currentPID, until: ContinuousClock.now.advanced(by: .seconds(maximumWait)))
        _ = signalGroup(currentPID, signal: SIGKILL)
        reapLeader(currentPID)
        stateLock.lock(); pid = 0; stateLock.unlock()
    }

    private var isPreempted: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return preempted
    }

    private func leaderUnreaped(pid: pid_t) -> Bool {
        var info = siginfo_t()
        let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        return result == 0 && info.si_pid == 0
    }

    private func waitForLeaderExitWithoutReaping(pid: pid_t, seconds: TimeInterval, preemptible: Bool) -> Bool {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < end {
            if !leaderUnreaped(pid: pid) { return true }
            if preemptible && isPreempted { break }
            usleep(10_000)
        }
        return !leaderUnreaped(pid: pid)
    }

    private func signalGroup(_ pid: pid_t, signal: Int32) -> Bool {
        if killpg(pid, signal) == 0 { return true }
        return errno == EPERM
    }

    /// Waits until no live process is left in the group, or `end`. An exited, unreaped leader
    /// alone reads as EPERM, so the grace is not spent once everything has exited.
    private func waitForGroupExit(_ pid: pid_t, until end: ContinuousClock.Instant) {
        while ContinuousClock.now < end, killpg(pid, 0) == 0 { usleep(10_000) }
    }

    private func reapLeader(_ pid: pid_t) {
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, 0)
            if result == pid || (result < 0 && errno == ECHILD) { return }
            if result < 0 && errno == EINTR { continue }
            return
        }
    }

    private func closeRemainingFDs() {
        for fd in [stdoutFD, stderrFD] where fd >= 0 { close(fd) }
        stdoutFD = -1; stderrFD = -1
    }

    private func makeTemporaryDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var template = Array(temporaryRoot.appendingPathComponent("vigil-probe-XXXXXX").path.utf8CString)
        guard mkdtemp(&template) != nil else { throw Failure.ioFailure }
        let end = template.firstIndex(of: 0) ?? template.endIndex
        return URL(fileURLWithPath: String(decoding: template[..<end].map(UInt8.init(bitPattern:)), as: UTF8.self), isDirectory: true)
    }

    private func removeTemporaryDirectory() {
        if let temporaryDirectory { try? FileManager.default.removeItem(at: temporaryDirectory) }
        temporaryDirectory = nil
    }
}

func realUserHome(fallback: URL) -> String {
    guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return fallback.path }
    return String(cString: directory)
}

func isExecutableRegularFile(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && access(url.path, X_OK) == 0
}

func isMachOFile(_ url: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url),
          let data = try? handle.read(upToCount: 4), data.count == 4 else { return false }
    let magic = data.withUnsafeBytes { $0.load(as: UInt32.self) }
    return [UInt32(MH_MAGIC), UInt32(MH_CIGAM), UInt32(MH_MAGIC_64), UInt32(MH_CIGAM_64), UInt32(FAT_MAGIC), UInt32(FAT_CIGAM)].contains(magic)
}

private func withCStringArray<R>(_ strings: [String], _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
    let pointers = strings.map { strdup($0) }
    defer { pointers.forEach { free($0) } }
    var mutable = pointers + [nil]
    return mutable.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
}
