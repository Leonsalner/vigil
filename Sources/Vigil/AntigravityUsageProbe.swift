import Darwin
import Foundation

public struct AntigravityProbeConfiguration: Sendable {
    public var executableURL: URL?
    public var userHome = FileManager.default.homeDirectoryForCurrentUser
    public var temporaryRoot = FileManager.default.temporaryDirectory
    public var lockDirectory: URL?
    public var deadline: TimeInterval = 50
    var systemCandidates = ["/opt/homebrew/bin/agy", "/usr/local/bin/agy"].map(URL.init(fileURLWithPath:))
    var searchPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
    public init(executableURL: URL? = nil) { self.executableURL = executableURL }
}

public final class AntigravityUsageProbe: @unchecked Sendable {
    static let arguments = ["-p", "/usage", "--output-format", "json", "--mode", "plan", "--sandbox", "--print-timeout", "45s"]
    private let configuration: AntigravityProbeConfiguration
    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: ProbeProcess] = [:]
    public init(configuration: AntigravityProbeConfiguration = .init()) { self.configuration = configuration }

    static func resolve(_ configuration: AntigravityProbeConfiguration) throws -> URL {
        let candidates = configuration.executableURL.map { [$0] } ?? (configuration.systemCandidates + configuration.searchPath.split(separator: ":").filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: String($0)).appendingPathComponent("agy") })
        for candidate in candidates {
            let resolved = candidate.resolvingSymlinksInPath()
            if isExecutableRegularFile(resolved) { return resolved }
        }
        throw AntigravityUsageError.executableUnavailable
    }
    public func stopForTermination() {
        lock.lock(); let active = Array(sessions.values); lock.unlock()
        for session in active { session.terminateSynchronously(maximumWait: 1) }
    }
    private func register(_ process: ProbeProcess, remove: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        if remove { sessions.removeValue(forKey: ObjectIdentifier(process)) }
        else { sessions[ObjectIdentifier(process)] = process }
    }
    public func read() async throws -> AntigravityUsageReading {
        let process = ProbeProcess(temporaryRoot: configuration.temporaryRoot, limits: .init(maxStderrDrainBytes: 64 * 1_024))
        register(process)
        defer { register(process, remove: true) }
        let configuration = self.configuration
        // Blocking reads and waits run on GCD like the Codex and Claude probes, never on the
        // cooperative pool, so a slow child can't starve other Swift tasks (the CLI socket).
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do { continuation.resume(returning: try Self.run(process, configuration: configuration)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { process.markCancelled() }
    }

    private static func run(_ process: ProbeProcess, configuration: AntigravityProbeConfiguration) throws -> AntigravityUsageReading {
        defer { process.cleanup(exitGrace: 0, termGrace: 1); process.releaseLock() }
        do {
            let executable = try Self.resolve(configuration)
            try process.acquireLock(directory: configuration.lockDirectory ?? configuration.userHome.appendingPathComponent("Library/Application Support/Vigil/ProbeLocks"), name: ProbeProcess.lockName(prefix: "antigravity", canonicalPath: configuration.userHome.resolvingSymlinksInPath().path))
            try process.spawn(executable: executable, arguments: Self.arguments) { temporary in
                ["HOME=\(configuration.userHome.path)", "USER=\(NSUserName())", "LOGNAME=\(NSUserName())", "LANG=en_US.UTF-8", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR=\(temporary.path)"]
            }
            process.closeInput()
            let end = ContinuousClock.now.advanced(by: .seconds(configuration.deadline))
            while ContinuousClock.now < end {
                try process.throwIfCancelled()
                process.drainStderr()
                if let document = try process.documentAtEOF() {
                    guard let status = process.exitCode else { usleep(10_000); continue }
                    let result = Result { try AntigravityUsageParser.reading(from: document) }
                    if case .failure(let error as AntigravityUsageError) = result, error == .unexpectedActivity {
                        throw error
                    }
                    guard status == 0 else { throw AntigravityUsageError.childExited }
                    return try result.get()
                }
                usleep(10_000)
            }
            throw AntigravityUsageError.timedOut
        } catch let error as AntigravityUsageError { throw error }
        catch let error as ProbeProcess.Failure {
            switch error {
            case .busy: throw AntigravityUsageError.busy
            case .cancelled: throw AntigravityUsageError.cancelled
            case .childExited: throw AntigravityUsageError.childExited
            default: throw AntigravityUsageError.protocolFailure
            }
        }
    }
}
