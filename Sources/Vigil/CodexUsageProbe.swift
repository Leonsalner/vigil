import Darwin
import Foundation

public struct ResolvedCodexExecutable: Equatable, Sendable {
    public let executableURL: URL
    public let version: String?
    public let managedPackageRoot: URL?
}

public struct CodexProbeConfiguration: Sendable {
    public var executableURL: URL?
    public var userHome: URL
    public var lockDirectory: URL
    public var temporaryRoot: URL
    public var deadline: TimeInterval
    public var exitGrace: TimeInterval
    public var termGrace: TimeInterval
    var beforeSpawn: (@Sendable () -> Void)?
    /// Codex 2's chosen home; nil inside means none chosen, which reads as missing.
    public var codex2Home = CodexHomeFolder()

    public init(
        executableURL: URL? = nil,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        lockDirectory: URL? = nil,
        temporaryRoot: URL = FileManager.default.temporaryDirectory,
        deadline: TimeInterval = 20,
        exitGrace: TimeInterval = 1,
        termGrace: TimeInterval = 1
    ) {
        self.init(
            executableURL: executableURL,
            userHome: userHome,
            lockDirectory: lockDirectory,
            temporaryRoot: temporaryRoot,
            deadline: deadline,
            exitGrace: exitGrace,
            termGrace: termGrace,
            beforeSpawn: nil
        )
    }

    init(
        executableURL: URL?,
        userHome: URL,
        lockDirectory: URL?,
        temporaryRoot: URL,
        deadline: TimeInterval,
        exitGrace: TimeInterval,
        termGrace: TimeInterval,
        beforeSpawn: (@Sendable () -> Void)?
    ) {
        self.executableURL = executableURL
        self.userHome = userHome
        self.lockDirectory = lockDirectory ?? userHome.appendingPathComponent("Library/Application Support/Vigil/ProbeLocks", isDirectory: true)
        self.temporaryRoot = temporaryRoot
        self.deadline = deadline
        self.exitGrace = exitGrace
        self.termGrace = termGrace
        self.beforeSpawn = beforeSpawn
    }
}

public enum CodexExecutableResolver {
    public static func resolve(configuration: CodexProbeConfiguration) throws -> ResolvedCodexExecutable {
        var candidates: [URL] = []
        if let injected = configuration.executableURL {
            let resolved = injected.resolvingSymlinksInPath()
            var info = stat()
            if lstat(resolved.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
               access(resolved.path, X_OK) == 0 {
                return ResolvedCodexExecutable(executableURL: resolved, version: nil, managedPackageRoot: nil)
            }
        }
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map { URL(fileURLWithPath: String($0)).appendingPathComponent("codex") }
        }
        candidates += ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"].map(URL.init(fileURLWithPath:))
        candidates.append(configuration.userHome.appendingPathComponent(".local/bin/codex"))

        let fnm = configuration.userHome.appendingPathComponent(".local/share/fnm")
        candidates.append(fnm.appendingPathComponent("aliases/default/lib/node_modules/@openai/codex/bin/codex.js"))
        let versions = fnm.appendingPathComponent("node-versions")
        let installed = (try? FileManager.default.contentsOfDirectory(at: versions, includingPropertiesForKeys: nil)) ?? []
        for version in installed.sorted(by: { compareVersions(semanticNodeVersion($0.lastPathComponent), semanticNodeVersion($1.lastPathComponent)) }) {
            candidates.append(version.appendingPathComponent("installation/lib/node_modules/@openai/codex/bin/codex.js"))
        }

        var seen = Set<String>()
        for candidate in candidates where !candidate.path.contains("fnm_multishells") {
            let resolved = candidate.resolvingSymlinksInPath()
            guard seen.insert(resolved.path).inserted else { continue }
            if let result = validate(candidate: resolved) { return result }
        }
        throw CodexUsageError.executableUnavailable
    }

    private static func semanticNodeVersion(_ raw: String) -> [Int] {
        raw.trimmingCharacters(in: CharacterSet(charactersIn: "v"))
            .split(separator: ".").map { Int($0) ?? 0 }
    }

    private static func compareVersions(_ lhs: [Int], _ rhs: [Int]) -> Bool {
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left > right }
        }
        return false
    }

    private static func validate(candidate: URL) -> ResolvedCodexExecutable? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        if candidate.lastPathComponent == "codex.js" {
            let packageRoot = candidate.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
            #if arch(arm64)
            let packageName = "codex-darwin-arm64"
            let triple = "aarch64-apple-darwin"
            #else
            let packageName = "codex-darwin-x64"
            let triple = "x86_64-apple-darwin"
            #endif
            let platformRoot = packageRoot.appendingPathComponent("node_modules/@openai/\(packageName)")
            let vendorRoot = platformRoot.appendingPathComponent("vendor/\(triple)")
            let manifestURL = vendorRoot.appendingPathComponent("codex-package.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (manifest["layoutVersion"] as? NSNumber)?.intValue == 1,
                  manifest["target"] as? String == triple,
                  manifest["entrypoint"] as? String == "bin/codex" else { return nil }
            let executable = vendorRoot.appendingPathComponent("bin/codex").resolvingSymlinksInPath()
            guard isExecutableRegularFile(executable) else { return nil }
            return ResolvedCodexExecutable(executableURL: executable, version: manifest["version"] as? String, managedPackageRoot: packageRoot)
        }
        guard isMachOFile(candidate), isExecutableRegularFile(candidate) else { return nil }
        return ResolvedCodexExecutable(executableURL: candidate, version: nil, managedPackageRoot: nil)
    }
}

public final class CodexUsageProbe: @unchecked Sendable {
    private let configuration: CodexProbeConfiguration
    private let sessionsLock = NSLock()
    private var sessions: [ObjectIdentifier: ProbeSession] = [:]

    public var codex2Home: CodexHomeFolder { configuration.codex2Home }

    public init(configuration: CodexProbeConfiguration = CodexProbeConfiguration()) {
        self.configuration = configuration
    }

    public func read(account: CodexAccountID) async throws -> CodexUsageSnapshot {
        let session = ProbeSession(account: account, configuration: configuration)
        register(session)
        defer {
            unregister(session)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do { continuation.resume(returning: try session.run()) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            session.cancel()
        }
    }

    /// One explicitly confirmed reset use: preflight read, one consume, one read. Never retried.
    public func useReset(_ request: CodexResetRequest) async -> CodexResetReport {
        let session = ProbeSession(account: request.account, configuration: configuration)
        register(session)
        defer {
            unregister(session)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: session.runUse(request))
                }
            }
        } onCancel: {
            session.cancel()
        }
    }

    public func stopForTermination() {
        sessionsLock.lock()
        let active = Array(sessions.values)
        sessionsLock.unlock()
        active.forEach { $0.terminateSynchronously(maximumWait: 1.2 / Double(max(active.count, 1))) }
    }

    private func register(_ session: ProbeSession) {
        sessionsLock.lock()
        sessions[ObjectIdentifier(session)] = session
        sessionsLock.unlock()
    }

    private func unregister(_ session: ProbeSession) {
        sessionsLock.lock()
        sessions.removeValue(forKey: ObjectIdentifier(session))
        sessionsLock.unlock()
    }
}

/// An integer response ID; booleans, fractions and strings are not IDs.
func codexResponseID(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return Int(exactly: number.doubleValue)
}

private final class ProbeSession: @unchecked Sendable {
    private let account: CodexAccountID
    private let configuration: CodexProbeConfiguration
    private let process: ProbeProcess
    private var deadlineStart = ContinuousClock.now

    init(account: CodexAccountID, configuration: CodexProbeConfiguration) {
        self.account = account
        self.configuration = configuration
        self.process = ProbeProcess(temporaryRoot: configuration.temporaryRoot)
    }

    func cancel() {
        process.markCancelled()
        terminateSynchronously(maximumWait: configuration.termGrace)
    }

    func run() throws -> CodexUsageSnapshot {
        do {
            return try withSession { resolved, email in try readLimits(id: 3, resolved: resolved, email: email) }
        } catch let failure as ProbeProcess.Failure { throw Self.map(failure) }
    }

    private enum UseStage { case preflight, dispatched, replied }

    /// Each step gets the full deadline. After the consume write begins, a failure is never "not sent".
    func runUse(_ request: CodexResetRequest) -> CodexResetReport {
        var stage = UseStage.preflight
        var report = CodexResetReport(outcome: .unknown)
        deadlineStart = .now
        do {
            try withSession { resolved, email in
                let preflight = try readLimits(id: 3, resolved: resolved, email: email)
                guard CodexUsageRow.identity(of: preflight) == request.expectedIdentity,
                      let resets = preflight.bankedResets, resets.count > 0,
                      request.creditID.map({ id in resets.available.contains { $0.id == id } }) ?? true else {
                    report = CodexResetReport(outcome: .targetChanged, reading: preflight)
                    return
                }
                var params: [String: Any] = ["idempotencyKey": UUID().uuidString]
                if let creditID = request.creditID { params["creditId"] = creditID }
                // A cancel before this point is "not sent"; from here on nothing is.
                try process.throwIfCancelled()
                stage = .dispatched
                deadlineStart = .now
                try send(["id": 4, "method": "account/rateLimitResetCredit/consume", "params": params])
                report.outcome = Self.resetOutcome(try awaitMessage(id: 4))
                stage = .replied
                deadlineStart = .now
                do { report.reading = try readLimits(id: 5, resolved: resolved, email: email) }
                catch { report.refreshFailure = Self.map(any: error) }
            }
        } catch {
            switch stage {
            case .preflight: report = CodexResetReport(outcome: .notSent(Self.map(any: error)))
            case .dispatched: report = CodexResetReport(outcome: .unknown)
            case .replied: if report.reading == nil, report.refreshFailure == nil { report.refreshFailure = Self.map(any: error) }
            }
        }
        return report
    }

    private static func resetOutcome(_ reply: [String: Any]) -> CodexResetOutcome {
        if let error = reply["error"] {
            return ((error as? [String: Any])?["code"] as? NSNumber)?.intValue == -32601 ? .unsupported : .unknown
        }
        switch (reply["result"] as? [String: Any])?["outcome"] as? String {
        case "reset": return .reset
        case "alreadyRedeemed": return .alreadyRedeemed
        case "nothingToReset": return .nothingToReset
        case "noCredit": return .noCredit
        default: return .unknown
        }
    }

    /// Resolve, verify the home, lock, spawn and handshake through `account/read`, then run `body`.
    private func withSession<T>(_ body: (ResolvedCodexExecutable, String?) throws -> T) throws -> T {
        let resolved = try CodexExecutableResolver.resolve(configuration: configuration)
        // The single no-spawn choke point: a Codex child would create a missing home, so an
        // absent account folder, or none chosen, fails here whatever the row's earlier evidence.
        guard let requestedHome = (account == .codex2 ? configuration.codex2Home.url : account.homeURL(userHome: configuration.userHome))
            .map({ $0.resolvingSymlinksInPath() }),
            UsageSetupCheck.directoryExists(requestedHome) else { throw CodexUsageError.accountHomeMissing }
        try process.acquireLock(
            directory: configuration.lockDirectory,
            name: ProbeProcess.lockName(prefix: "codex", canonicalPath: requestedHome.path)
        )
        defer { process.releaseLock() }
        configuration.beforeSpawn?()
        try spawn(resolved: resolved, codexHome: requestedHome)
        defer { process.cleanup(exitGrace: configuration.exitGrace, termGrace: configuration.termGrace) }

        let initialize: [String: Any] = [
            "id": 1, "method": "initialize",
            "params": ["clientInfo": ["name": "vigil_probe", "title": "Vigil probe", "version": "0.3.0"]]
        ]
        try send(initialize)
        let initResult = try awaitResponse(id: 1)
        guard let returnedHome = initResult["codexHome"] as? String,
              canonicalPath(returnedHome) == canonicalPath(requestedHome.path) else { throw CodexUsageError.wrongHome }
        try send(["method": "initialized", "params": [:] as [String: Any]])
        try send(["id": 2, "method": "account/read", "params": ["refreshToken": false]])
        let accountResult = try awaitResponse(id: 2)
        guard let accountValue = accountResult["account"], !(accountValue is NSNull) else { throw CodexUsageError.loginRequired }
        guard let accountObject = accountValue as? [String: Any], let type = accountObject["type"] as? String else {
            throw CodexUsageError.protocolFailure
        }
        guard type == "chatgpt" else { throw CodexUsageError.unsupportedAccount }
        return try body(resolved, accountObject["email"] as? String)
    }

    private func readLimits(id: Int, resolved: ResolvedCodexExecutable, email: String?) throws -> CodexUsageSnapshot {
        try send([
            "id": id, "method": "account/rateLimits/read",
            "params": ["excludeResetCreditDetails": false]
        ])
        let limits = try awaitResponse(id: id)
        let data = try JSONSerialization.data(withJSONObject: limits)
        return try CodexUsageParser.snapshot(
            from: data,
            receivedAt: Date(),
            email: email,
            accountID: limits["accountId"] as? String,
            codexVersion: resolved.version
        )
    }

    private static func map(any error: Error) -> CodexUsageError {
        if let error = error as? CodexUsageError { return error }
        if let failure = error as? ProbeProcess.Failure { return map(failure) }
        return .protocolFailure
    }

    private static func map(_ failure: ProbeProcess.Failure) -> CodexUsageError {
        switch failure {
        case .busy: .busy
        case .cancelled: .cancelled
        case .childExited: .childExited
        case .ioFailure, .oversize: .protocolFailure
        case .writeTimedOut: .timedOut
        }
    }

    private func spawn(resolved: ResolvedCodexExecutable, codexHome: URL) throws {
        let userHome = realUserHome(fallback: configuration.userHome)
        try process.spawn(
            executable: resolved.executableURL,
            arguments: ["-s", "read-only", "-a", "never", "app-server"]
        ) { dir in
            var environment = [
                "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME=\(userHome)",
                "TMPDIR=\(dir.path)",
                "LANG=en_US.UTF-8",
                "CODEX_HOME=\(codexHome.path)"
            ]
            if let root = resolved.managedPackageRoot {
                environment.append("CODEX_MANAGED_PACKAGE_ROOT=\(root.path)")
                environment.append("CODEX_MANAGED_BY_NPM=1")
            }
            return environment
        }
    }

    private func awaitResponse(id: Int) throws -> [String: Any] {
        let object = try awaitMessage(id: id)
        if object["error"] != nil { throw CodexUsageError.protocolFailure }
        guard let result = object["result"] as? [String: Any] else { throw CodexUsageError.protocolFailure }
        return result
    }

    /// The whole reply for `id`, error or result; server requests are refused, notifications skipped.
    private func awaitMessage(id: Int) throws -> [String: Any] {
        while ContinuousClock.now < stepDeadline {
            try process.throwIfCancelled()
            process.drainStderr()
            var next = try process.nextLine()
            // Once the leader has exited all its output is in the pipe: drain it before reporting exit.
            if next == nil, process.leaderExited {
                next = try process.nextLine()
                if next == nil { throw CodexUsageError.childExited }
            }
            guard let line = next else { usleep(10_000); continue }
            guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw CodexUsageError.protocolFailure }
            if object["method"] is String {
                if let requestID = object["id"] {
                    try send(["id": requestID, "error": ["code": -32601, "message": "unsupported"]])
                }
                continue
            }
            guard let responseID = codexResponseID(object["id"]) else { throw CodexUsageError.protocolFailure }
            guard responseID == id else { continue }
            return object
        }
        throw CodexUsageError.timedOut
    }

    private var stepDeadline: ContinuousClock.Instant { deadlineStart.advanced(by: .seconds(configuration.deadline)) }

    /// Every write is bounded by the current step's deadline, so a child that stops reading can't
    /// hold the session past it.
    private func send(_ object: [String: Any]) throws {
        try process.writeLine(object, deadline: stepDeadline)
    }

    func terminateSynchronously(maximumWait: TimeInterval) {
        process.terminateSynchronously(maximumWait: maximumWait)
    }

    private func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
