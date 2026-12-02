import Darwin
import Foundation

struct DevinProbeConfiguration: Sendable {
    var executableURL: URL?
    var userHome = FileManager.default.homeDirectoryForCurrentUser
    var temporaryRoot = FileManager.default.temporaryDirectory
    var lockDirectory: URL?
    var deadline: TimeInterval = 10
    var searchPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
}

/// A best-effort attempt to make Devin update its cache. Only the cache reader supplies usage.
final class DevinUsageProbe: @unchecked Sendable {
    enum Failure: Error, Equatable {
        case executableUnavailable
        case timedOut
    }

    private static let arguments = ["list", "--format", "json", "--process-model", "in-process"]

    private let configuration: DevinProbeConfiguration
    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: ProbeProcess] = [:]
    private var isTerminating = false

    init(configuration: DevinProbeConfiguration = .init()) {
        self.configuration = configuration
    }

    static func resolve(_ configuration: DevinProbeConfiguration) throws -> URL {
        let homeCandidate = configuration.userHome.appendingPathComponent(".local/bin/devin")
        let systemCandidates = ["/opt/homebrew/bin/devin", "/usr/local/bin/devin"].map(URL.init(fileURLWithPath:))
        let pathCandidates = configuration.searchPath.split(separator: ":").filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: String($0)).appendingPathComponent("devin")
        }
        let candidates = configuration.executableURL.map { [$0] } ?? ([homeCandidate] + systemCandidates + pathCandidates)
        for candidate in candidates {
            let resolved = candidate.resolvingSymlinksInPath()
            if isExecutableRegularFile(resolved) { return resolved }
        }
        throw Failure.executableUnavailable
    }

    func stopForTermination() {
        let active = lock.withLock {
            isTerminating = true
            return Array(sessions.values)
        }
        for process in active { process.terminateSynchronously(maximumWait: 1) }
    }

    func refresh() async throws {
        let configuration = self.configuration
        let process = ProbeProcess(temporaryRoot: configuration.temporaryRoot)
        let id = ObjectIdentifier(process)
        try lock.withLock {
            guard !isTerminating else { throw ProbeProcess.Failure.cancelled }
            sessions[id] = process
        }
        defer { lock.withLock { _ = sessions.removeValue(forKey: id) } }

        // The blocking child I/O runs off the cooperative pool, as in the other CLI probes.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try Self.run(process, configuration: configuration) })
                }
            }
        } onCancel: { process.markCancelled() }
    }

    private static func run(_ process: ProbeProcess, configuration: DevinProbeConfiguration) throws {
        defer {
            process.cleanup(exitGrace: 0, termGrace: 1)
            process.releaseLock()
        }
        try process.throwIfCancelled()
        let executable = try resolve(configuration)
        let home = configuration.userHome
        let locks = configuration.lockDirectory ?? home.appendingPathComponent("Library/Application Support/Vigil/ProbeLocks")
        try process.acquireLock(directory: locks, name: ProbeProcess.lockName(prefix: "devin", canonicalPath: home.resolvingSymlinksInPath().path))
        let deadline = ContinuousClock.now + .seconds(configuration.deadline)
        try process.spawn(executable: executable, arguments: arguments) { temporary in
            ["HOME=\(home.path)", "USER=\(NSUserName())", "LOGNAME=\(NSUserName())", "LANG=en_US.UTF-8",
             "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR=\(temporary.path)"]
        }
        process.closeInput()
        guard let status = try process.waitDiscardingOutput(until: deadline) else { throw Failure.timedOut }
        try process.throwIfCancelled()
        guard status == 0 else { throw ProbeProcess.Failure.childExited }
    }
}
