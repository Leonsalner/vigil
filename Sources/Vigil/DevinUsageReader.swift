import Darwin
import Foundation

public struct DevinUsageReading: Equatable, Sendable {
    public let fetchedAt: Date
    public let weekly: UsageWindow?
    public let weeklyReported: Bool
}

public enum DevinUsageError: Error, Equatable, Sendable {
    case unrecognized, weeklyNotReported, unreadable
}

public enum DevinUsageOutcome: Equatable, Sendable {
    case notSetUp, noReading
    case reading(DevinUsageReading)
    case failed(DevinUsageError)
}

enum DevinParsedFile: Equatable, Sendable {
    case weekly(fetchedAtSecs: UInt64, remaining: UInt64, resetsAtSecs: UInt64?)
    case weeklyNotReported(fetchedAtSecs: UInt64)
    case unrecognized
}

public actor DevinUsageReader {
    /// Reads a file by name inside an open cache-folder descriptor.
    public typealias FileReader = @Sendable (_ directory: Int32, _ name: String) throws -> Data
    public typealias Sleeper = @Sendable (Duration) async -> Void

    static let maxBytes = 1 << 20
    static let maxCandidates = 512
    static let retryDelay = Duration.milliseconds(25)

    struct Candidate: Equatable, Sendable {
        let name: String
        let size: UInt64
        let modified: Date
    }

    nonisolated let userHome: URL
    private let folder: URL
    private var parsed: [String: (candidate: Candidate, file: DevinParsedFile)] = [:]
    private let readFile: FileReader
    private let sleep: Sleeper

    public init(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        readFile: @escaping FileReader = DevinUsageReader.readBounded,
        sleep: @escaping Sleeper = { try? await Task.sleep(for: $0) }
    ) {
        self.userHome = userHome
        folder = Self.folder(userHome: userHome)
        self.readFile = readFile
        self.sleep = sleep
    }

    nonisolated static func folder(userHome: URL) -> URL {
        userHome.appendingPathComponent(".cache/devin/cli", isDirectory: true)
    }

    public func read(now: Date = Date()) async -> DevinUsageOutcome {
        guard !Task.isCancelled else { return .failed(.unreadable) }
        guard Self.isDirectory(folder.deletingLastPathComponent()), Self.isDirectory(folder) else {
            parsed = [:]
            return .notSetUp
        }
        // Listing, reads and the retry stay inside the folder opened here, even if a path is swapped later.
        guard let directory = Self.openFolder(folder) else { return .failed(.unreadable) }
        defer { close(directory) }
        guard let candidates = Self.candidates(in: directory) else { return .failed(.unreadable) }
        let names = Set(candidates.map(\.name))
        parsed = parsed.filter { names.contains($0.key) }
        guard let newest = candidates.first else { return .noReading }

        var results = candidates.map { load($0, in: directory, reuse: true) }
        if Self.usable(results[0], now: now) == nil {
            await sleep(Self.retryDelay)
            guard !Task.isCancelled,
                  let retried = Self.stat(newest.name, in: directory).flatMap({ load($0, in: directory, reuse: false) }) else {
                return .failed(.unreadable)
            }
            guard Self.usable(retried, now: now) != nil else { return .failed(.unrecognized) }
            results[0] = retried
        }

        var winner: (name: String, secs: UInt64, file: DevinParsedFile)?
        for (candidate, result) in zip(candidates, results) {
            guard let secs = Self.usable(result, now: now), let result else { continue }
            if let best = winner, (best.secs, best.name) >= (secs, candidate.name) { continue }
            winner = (candidate.name, secs, result)
        }
        guard let winner, let reading = Self.reading(winner.file) else { return .failed(.unrecognized) }
        return .reading(reading)
    }

    public func clearCache() { parsed = [:] }

    /// A structural parse, or nil when the file could not be read.
    private func load(_ candidate: Candidate, in directory: Int32, reuse: Bool) -> DevinParsedFile? {
        guard !Task.isCancelled else { return nil }
        if reuse, let entry = parsed[candidate.name], entry.candidate == candidate { return entry.file }
        guard let data = try? readFile(directory, candidate.name) else { return nil }
        let file = Self.parse(data)
        parsed[candidate.name] = (candidate, file)
        return file
    }

    /// The file's `fetched_at_secs` when it can win at `now`.
    private nonisolated static func usable(_ file: DevinParsedFile?, now: Date) -> UInt64? {
        let secs: UInt64
        switch file {
        case .weekly(let fetched, _, _), .weeklyNotReported(let fetched): secs = fetched
        case .unrecognized, nil: return nil
        }
        return Double(secs) <= now.timeIntervalSince1970 + 300 ? secs : nil
    }

    private nonisolated static func reading(_ file: DevinParsedFile) -> DevinUsageReading? {
        switch file {
        case .weekly(let fetched, let remaining, let reset):
            let fetchedAt = Date(timeIntervalSince1970: TimeInterval(fetched))
            let window = UsageWindow(
                durationMinutes: 10_080, usedPercent: Double(100 - remaining),
                resetsAt: reset.map { Date(timeIntervalSince1970: TimeInterval($0)) }, observedAt: fetchedAt
            )
            return DevinUsageReading(fetchedAt: fetchedAt, weekly: window, weeklyReported: true)
        case .weeklyNotReported(let fetched):
            return DevinUsageReading(fetchedAt: Date(timeIntervalSince1970: TimeInterval(fetched)), weekly: nil, weeklyReported: false)
        case .unrecognized: return nil
        }
    }

    // MARK: Discovery

    private nonisolated static func isDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    /// Opens `devin`, then `cli` inside it, neither through a symlink. The caller closes it.
    nonisolated static func openFolder(_ folder: URL) -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(folder.deletingLastPathComponent().path, flags)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        let directory = openat(parent, folder.lastPathComponent, flags)
        return directory >= 0 ? directory : nil
    }

    /// Regular, non-symlink files of at most 1 MiB, newest first by `(modificationDate, name)`.
    nonisolated static func candidates(in directory: Int32) -> [Candidate]? {
        let listing = dup(directory)
        guard listing >= 0 else { return nil }
        guard let stream = fdopendir(listing) else { close(listing); return nil }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            names.append(withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) })
        }
        let candidates = names.filter(validName).compactMap { stat($0, in: directory) }
        return Array(candidates.sorted { ($0.modified, $0.name) > ($1.modified, $1.name) }.prefix(maxCandidates))
    }

    private nonisolated static func stat(_ name: String, in directory: Int32) -> Candidate? {
        var info = Darwin.stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= maxBytes else { return nil }
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
        return Candidate(name: name, size: UInt64(info.st_size), modified: modified)
    }

    private nonisolated static func validName(_ name: String) -> Bool {
        let bytes = Array(name.utf8), prefix = Array("user_status.".utf8), suffix = Array(".bin".utf8)
        guard bytes.count > prefix.count + suffix.count, bytes.starts(with: prefix), bytes.suffix(suffix.count).elementsEqual(suffix) else { return false }
        let hash = bytes[prefix.count..<(bytes.count - suffix.count)]
        return hash.count <= 128 && hash.allSatisfy { isAlphanumeric($0) || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-") }
    }

    private nonisolated static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    // MARK: Parsing

    /// Only these three fields are declared, so `identity_digest` is never decoded.
    private struct Envelope: Decodable {
        let version: Int
        let fetchedAtSecs: Int64
        let payload: String
        enum CodingKeys: String, CodingKey { case version, fetchedAtSecs = "fetched_at_secs", payload }
    }

    nonisolated static func parse(_ data: Data) -> DevinParsedFile {
        guard data.count <= maxBytes,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.version == 1, envelope.fetchedAtSecs > 0,
              let payload = decodeBase64(envelope.payload), payload.count <= maxBytes
        else { return .unrecognized }
        return parsePayload([UInt8](payload), fetchedAtSecs: UInt64(envelope.fetchedAtSecs))
    }

    /// Standard alphabet only; padding is optional but must be valid when present.
    nonisolated static func decodeBase64(_ text: String) -> Data? {
        var bytes = Array(text.utf8)
        var padding = 0
        while bytes.last == UInt8(ascii: "=") { bytes.removeLast(); padding += 1 }
        guard bytes.allSatisfy({ isAlphanumeric($0) || $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: "/") }) else { return nil }
        switch (bytes.count % 4, padding) {
        case (0, 0), (2, 0), (3, 0), (2, 2), (3, 1): break
        default: return nil
        }
        bytes += Array(repeating: UInt8(ascii: "="), count: (4 - bytes.count % 4) % 4)
        return Data(base64Encoded: Data(bytes))
    }

    private nonisolated static func parsePayload(_ bytes: [UInt8], fetchedAtSecs fetched: UInt64) -> DevinParsedFile {
        var plan: Range<Int>?, planCount = 0
        let valid = walk(bytes, bytes.indices) { field, value in
            guard field == 13 else { return true }
            guard case .bytes(let range) = value else { return false }
            plan = range
            planCount += 1
            return planCount == 1
        }
        guard valid, let plan else { return .unrecognized }

        var remaining: UInt64?, reset: UInt64?, isValid = true
        let inner = walk(bytes, plan) { field, value in
            switch field {
            case 15:
                guard remaining == nil, case .varint(let number) = value, number <= 100 else { isValid = false; return false }
                remaining = number
            case 18:
                guard reset == nil, case .varint(let number) = value else { isValid = false; return false }
                reset = number
            default: break
            }
            return true
        }
        guard inner, isValid else { return .unrecognized }
        if let reset, !(fetched < reset && reset <= fetched + 7 * 86_400 + 3_600) { return .unrecognized }
        // Inferred, not documented: a zero field 15 seems omitted (99% used, then no 15 with the same reset).
        guard let remaining else {
            return reset.map { .weekly(fetchedAtSecs: fetched, remaining: 0, resetsAtSecs: $0) } ?? .weeklyNotReported(fetchedAtSecs: fetched)
        }
        return .weekly(fetchedAtSecs: fetched, remaining: remaining, resetsAtSecs: reset)
    }

    enum ProtoValue: Equatable, Sendable {
        case varint(UInt64), fixed64, bytes(Range<Int>), fixed32

        var wireType: Int {
            switch self { case .varint: 0; case .fixed64: 1; case .bytes: 2; case .fixed32: 5 }
        }
    }

    /// Walks the fields in `range` by byte offset; false on any malformed or unsupported field.
    nonisolated static func walk(_ bytes: [UInt8], _ range: Range<Int>, _ visit: (UInt64, ProtoValue) -> Bool) -> Bool {
        var index = range.lowerBound
        let end = range.upperBound
        while index < end {
            guard let key = varint(bytes, &index, end: end), key >> 3 > 0 else { return false }
            let value: ProtoValue
            switch key & 7 {
            case 0:
                guard let number = varint(bytes, &index, end: end) else { return false }
                value = .varint(number)
            case 1:
                guard end - index >= 8 else { return false }
                index += 8
                value = .fixed64
            case 2:
                guard let length = varint(bytes, &index, end: end), length <= UInt64(end - index) else { return false }
                value = .bytes(index..<(index + Int(length)))
                index += Int(length)
            case 5:
                guard end - index >= 4 else { return false }
                index += 4
                value = .fixed32
            default: return false
            }
            guard visit(key >> 3, value) else { return false }
        }
        return true
    }

    /// At most 10 bytes, the 10th no more than 0x01, so the value fits in `UInt64`.
    private nonisolated static func varint(_ bytes: [UInt8], _ index: inout Int, end: Int) -> UInt64? {
        var value: UInt64 = 0
        for shift in 0..<10 {
            guard index < end else { return nil }
            let byte = bytes[index]
            index += 1
            if shift == 9, byte > 0x01 { return nil }
            value |= UInt64(byte & 0x7f) << (7 * shift)
            if byte & 0x80 == 0 { return value }
        }
        return nil
    }

    private struct ReadError: Error {}

    /// Opens `name` inside `directory` without following symlinks and reads at most 1 MiB from a regular file.
    public nonisolated static func readBounded(_ directory: Int32, _ name: String) throws -> Data {
        let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw ReadError() }
        defer { close(descriptor) }
        var info = Darwin.stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes else { throw ReadError() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count >= 0 else { throw ReadError() }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
            guard data.count <= maxBytes else { throw ReadError() }
        }
    }
}
