import Darwin
import Foundation

public struct ResolvedClaudeExecutable: Equatable, Sendable {
    public let executableURL: URL
    public let version: String?
}

public struct ClaudeProbeConfiguration: Sendable {
    public var executableURL: URL?
    public var userHome: URL
    public var lockDirectory: URL
    public var temporaryRoot: URL
    public var deadline: TimeInterval
    public var exitGrace: TimeInterval
    public var termGrace: TimeInterval
    /// Paths whose existence means managed policy could run hooks, MCP servers or policy helpers
    /// that `disableAllHooks` cannot switch off. Only existence is checked, never contents.
    public var managedPolicyPaths: [URL]
    /// A non-default Claude config folder (second account), passed as `CLAUDE_CONFIG_DIR` exactly as
    /// given. nil keeps the default `~/.claude` with no `CLAUDE_CONFIG_DIR` in the child environment.
    public var configDirectory: URL?
    /// Test-only: run against a disposable `HOME`/`CLAUDE_CONFIG_DIR`. Production never sets it.
    var disposableHome: URL?
    var limits: ProbeProcess.Limits
    /// Fixed install locations checked after `~/.local/bin/claude`; tests replace them.
    var systemCandidates = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"].map(URL.init(fileURLWithPath:))
    var beforeSpawn: (@Sendable () -> Void)?
    /// Test-only: receives sanitized frame shapes (keys and value types, never values).
    var shapeObserver: (@Sendable (String) -> Void)?

    public init(
        executableURL: URL? = nil,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        lockDirectory: URL? = nil,
        temporaryRoot: URL = FileManager.default.temporaryDirectory,
        deadline: TimeInterval = 25,
        exitGrace: TimeInterval = 2,
        termGrace: TimeInterval = 1,
        managedPolicyPaths: [URL]? = nil
    ) {
        self.executableURL = executableURL
        self.userHome = userHome
        self.lockDirectory = lockDirectory ?? userHome.appendingPathComponent("Library/Application Support/Vigil/ProbeLocks", isDirectory: true)
        self.temporaryRoot = temporaryRoot
        self.deadline = deadline
        self.exitGrace = exitGrace
        self.termGrace = termGrace
        self.managedPolicyPaths = managedPolicyPaths ?? Self.defaultManagedPolicyPaths(userHome: userHome)
        self.configDirectory = nil
        self.disposableHome = nil
        self.limits = ProbeProcess.Limits(maxStderrDrainBytes: 64 * 1_024)
        self.beforeSpawn = nil
        self.shapeObserver = nil
    }

    public static func defaultManagedPolicyPaths(userHome: URL) -> [URL] {
        let user = NSUserName()
        return [
            // managed-settings.json, managed-settings.d/ and anything else an admin deploys.
            URL(fileURLWithPath: "/Library/Application Support/ClaudeCode"),
            // MDM configuration profiles, device-wide and per-user.
            URL(fileURLWithPath: "/Library/Managed Preferences/com.anthropic.claudecode.plist"),
            URL(fileURLWithPath: "/Library/Managed Preferences/\(user)/com.anthropic.claudecode.plist"),
            // Cached server-managed settings delivered to Team/Enterprise organizations.
            userHome.appendingPathComponent(".claude/remote-settings.json"),
        ]
    }
}

public enum ClaudeExecutableResolver {
    public static let minimumVersion = [2, 1, 191]

    public static func resolve(configuration: ClaudeProbeConfiguration) throws -> ResolvedClaudeExecutable {
        // An injected executable (tests) is used as-is when it is an executable regular file.
        if let injected = configuration.executableURL?.resolvingSymlinksInPath(),
           !injected.path.contains("fnm_multishells"), isExecutableRegularFile(injected) {
            return ResolvedClaudeExecutable(executableURL: injected, version: nil)
        }
        var candidates = [configuration.userHome.appendingPathComponent(".local/bin/claude")]
        candidates += configuration.systemCandidates
        let versions = configuration.userHome.appendingPathComponent(".local/share/claude/versions")
        let installed = (try? FileManager.default.contentsOfDirectory(at: versions, includingPropertiesForKeys: nil)) ?? []
        candidates += installed
            .compactMap { url in semanticVersion(url.lastPathComponent).map { (url, $0) } }
            .sorted { isNewer($0.1, than: $1.1) }
            .map(\.0)

        var sawScript = false
        var seen = Set<String>()
        for candidate in candidates where !candidate.path.contains("fnm_multishells") {
            let resolved = candidate.resolvingSymlinksInPath()
            guard seen.insert(resolved.path).inserted, isExecutableRegularFile(resolved) else { continue }
            guard isMachOFile(resolved) else { sawScript = true; continue }
            let version = semanticVersion(resolved.lastPathComponent)
            if let version, isNewer(minimumVersion, than: version) { throw ClaudeUsageError.claudeTooOld }
            return ResolvedClaudeExecutable(executableURL: resolved, version: version.map { $0.map(String.init).joined(separator: ".") })
        }
        throw sawScript ? ClaudeUsageError.executableUnsupported : ClaudeUsageError.executableUnavailable
    }

    static func semanticVersion(_ raw: String) -> [Int]? {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { part in part.allSatisfy(\.isASCII) ? Int(part) : nil }
        return numbers.count == 3 ? numbers : nil
    }

    static func isNewer(_ lhs: [Int], than rhs: [Int]) -> Bool {
        for (left, right) in zip(lhs, rhs) where left != right { return left > right }
        return false
    }
}

/// Reads plan limits through Claude Code's experimental `get_usage` control request: the same
/// `initialize` → `get_usage` exchange the Agent SDK's usage method sends (SPEC N6).
public final class ClaudeUsageProbe: @unchecked Sendable {
    private let configuration: ClaudeProbeConfiguration
    private let sessionsLock = NSLock()
    private var sessions: [ObjectIdentifier: ClaudeProbeSession] = [:]

    public init(configuration: ClaudeProbeConfiguration = ClaudeProbeConfiguration()) {
        self.configuration = configuration
    }

    public func read() async throws -> ClaudeUsageReading {
        try await read(configDirectory: configuration.configDirectory)
    }

    /// One read against `configDirectory` (nil: the default `~/.claude`); quit still reaps it.
    public func read(configDirectory: URL?) async throws -> ClaudeUsageReading {
        var configuration = self.configuration
        configuration.configDirectory = configDirectory
        let session = ClaudeProbeSession(configuration: configuration)
        register(session)
        defer { unregister(session) }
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

    /// Quit path: preempts any EOF grace, TERMs the group, KILLs after at most 1 s, reaps.
    public func stopForTermination() {
        sessionsLock.lock()
        let active = Array(sessions.values)
        sessionsLock.unlock()
        active.forEach { $0.terminateSynchronously(maximumWait: 1.0 / Double(max(active.count, 1))) }
    }

    private func register(_ session: ClaudeProbeSession) {
        sessionsLock.lock(); sessions[ObjectIdentifier(session)] = session; sessionsLock.unlock()
    }

    private func unregister(_ session: ClaudeProbeSession) {
        sessionsLock.lock(); sessions.removeValue(forKey: ObjectIdentifier(session)); sessionsLock.unlock()
    }
}

final class ClaudeProbeSession: @unchecked Sendable {
    static let arguments = [
        "--output-format", "stream-json", "--verbose", "--input-format", "stream-json",
        "--tools", "", "--setting-sources=", "--strict-mcp-config", "--no-session-persistence",
        "--settings", #"{"disableAllHooks":true}"#,
    ]

    private let configuration: ClaudeProbeConfiguration
    private let process: ProbeProcess
    private var deadline = ContinuousClock.now

    init(configuration: ClaudeProbeConfiguration) {
        self.configuration = configuration
        self.process = ProbeProcess(temporaryRoot: configuration.temporaryRoot, limits: configuration.limits)
    }

    func cancel() {
        process.markCancelled()
        process.terminateSynchronously(maximumWait: configuration.termGrace)
    }

    func terminateSynchronously(maximumWait: TimeInterval) {
        process.terminateSynchronously(maximumWait: maximumWait)
    }

    func run() throws -> ClaudeUsageReading {
        do { return try runProtocol() } catch let failure as ProbeProcess.Failure { throw Self.map(failure) }
    }

    static func map(_ failure: ProbeProcess.Failure) -> ClaudeUsageError {
        switch failure {
        case .busy: .busy
        case .cancelled: .cancelled
        case .childExited: .childExited
        case .ioFailure, .oversize: .protocolFailure
        case .writeTimedOut: .timedOut
        }
    }

    static func environment(temporaryDirectory: URL, home: String, disposableHome: URL?, configDirectory: URL? = nil) -> [String] {
        var environment = [
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME=\(disposableHome?.path ?? home)",
            // The child names its Keychain login entry's account from USER; without it the login is not found.
            "USER=\(NSUserName())",
            "LOGNAME=\(NSUserName())",
            "LANG=en_US.UTF-8",
            "TMPDIR=\(temporaryDirectory.path)",
            "CLAUDE_CODE_ENTRYPOINT=sdk-ts",
            "CLAUDE_AGENT_SDK_CLIENT_APP=vigil/0.4.0",
            "CLAUDE_CODE_AUTO_CONNECT_IDE=false",
            "CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL=1",
            "ENABLE_CLAUDEAI_MCP_SERVERS=false",
            "DISABLE_AUTOUPDATER=1",
        ]
        if let configDirectory {
            environment.append("CLAUDE_CONFIG_DIR=\(configDirectory.path)")
        } else if let disposableHome {
            environment.append("CLAUDE_CONFIG_DIR=\(disposableHome.appendingPathComponent(".claude").path)")
        }
        return environment
    }

    private func runProtocol() throws -> ClaudeUsageReading {
        let customConfig = configuration.configDirectory
        // A missing folder would be created by the CLI; refuse before anything runs.
        if let customConfig, !UsageSetupCheck.directoryExists(customConfig) {
            throw ClaudeUsageError.configFolderMissing
        }
        let policyPaths = configuration.managedPolicyPaths
            + (customConfig.map { [$0.appendingPathComponent("remote-settings.json")] } ?? [])
        if policyPaths.contains(where: pathExists) {
            throw ClaudeUsageError.isolationUnavailable
        }
        let resolved = try ClaudeExecutableResolver.resolve(configuration: configuration)
        let configDirectory = (customConfig
            ?? (configuration.disposableHome ?? URL(fileURLWithPath: realUserHome(fallback: configuration.userHome)))
                .appendingPathComponent(".claude"))
            .resolvingSymlinksInPath().standardizedFileURL
        try process.acquireLock(
            directory: configuration.lockDirectory,
            name: ProbeProcess.lockName(prefix: "claude", canonicalPath: configDirectory.path)
        )
        defer { process.releaseLock() }
        configuration.beforeSpawn?()
        deadline = ContinuousClock.now.advanced(by: .seconds(configuration.deadline))
        let home = realUserHome(fallback: configuration.userHome)
        let disposableHome = configuration.disposableHome
        try process.spawn(executable: resolved.executableURL, arguments: Self.arguments) { dir in
            Self.environment(temporaryDirectory: dir, home: home, disposableHome: disposableHome, configDirectory: customConfig)
        }
        defer {
            process.cleanup(exitGrace: configuration.exitGrace, termGrace: configuration.termGrace, preemptible: true)
        }

        try send(["type": "control_request", "request_id": "vigil-1", "request": ["subtype": "initialize"]])
        let initialized = try awaitResponse(id: "vigil-1")
        guard case .success(let initPayload) = initialized, let initObject = initPayload as? [String: Any] else {
            throw ClaudeUsageError.protocolFailure
        }
        let account = try ClaudeAccountInfo(json: initObject["account"] ?? [String: Any]())
        configuration.shapeObserver?("account apiProvider=\(account.apiProvider ?? "absent") tokenSource=\(account.tokenSource ?? "absent") apiKeySource=\(account.apiKeySource ?? "absent")")
        try ClaudeUsageParser.classify(account: account)

        try send([
            "type": "control_request", "request_id": "vigil-2",
            "request": ["subtype": "get_usage", "skip_behaviors": true],
        ])
        switch try awaitResponse(id: "vigil-2") {
        case .success(let payload):
            return try ClaudeUsageParser.reading(
                from: payload, account: account, receivedAt: Date(), claudeVersion: resolved.version
            )
        case .error(let message):
            throw Self.classifyUsageError(message)
        }
    }

    enum Response {
        case success(Any)
        case error(String)
    }

    /// Only an explicit unknown-subtype or not-supported answer means the method is gone.
    static func classifyUsageError(_ message: String) -> ClaudeUsageError {
        let lowered = message.lowercased()
        if lowered.contains("unsupported control request subtype") || lowered.contains("get_usage is not supported")
            || lowered.contains("unknown control request") {
            return .methodUnavailable
        }
        if lowered.contains("not logged in") || lowered.contains("please run /login") || lowered.contains("login required")
            || lowered.contains("oauth token has expired") || lowered.contains("authentication_error") {
            return .loginRequired
        }
        return .limitsUnavailable
    }

    private func send(_ object: [String: Any]) throws {
        try process.writeLine(object, deadline: deadline)
    }

    private func awaitResponse(id: String) throws -> Response {
        while ContinuousClock.now < deadline {
            try process.throwIfCancelled()
            process.drainStderr()
            var next = try process.nextLine()
            // Once the leader has exited all its output is in the pipe: drain it before reporting exit.
            if next == nil, process.leaderExited {
                next = try process.nextLine()
                if next == nil { throw ClaudeUsageError.childExited }
            }
            if let line = next {
                guard String(data: line, encoding: .utf8) != nil,
                      let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let type = object["type"] as? String else { throw ClaudeUsageError.protocolFailure }
                configuration.shapeObserver?(Self.shape(of: object))
                switch type {
                case "control_response":
                    guard let response = object["response"] as? [String: Any],
                          let subtype = response["subtype"] as? String,
                          let requestID = response["request_id"] as? String else { throw ClaudeUsageError.protocolFailure }
                    guard requestID == id else { continue }
                    switch subtype {
                    case "success": return .success(response["response"] ?? [String: Any]())
                    case "error": return .error(response["error"] as? String ?? "")
                    default: throw ClaudeUsageError.protocolFailure
                    }
                case "control_request":
                    // Never approve or execute anything the CLI asks for.
                    guard let requestID = object["request_id"] as? String else { throw ClaudeUsageError.protocolFailure }
                    try send([
                        "type": "control_response",
                        "response": ["subtype": "error", "request_id": requestID, "error": "unsupported"],
                    ])
                case "assistant", "stream_event", "result":
                    // No prompt is ever sent; model output means the isolation assumption failed.
                    throw ClaudeUsageError.unexpectedActivity
                default:
                    continue
                }
            } else {
                usleep(10_000)
            }
        }
        throw ClaudeUsageError.timedOut
    }

    /// Keys and JSON types only; strings, numbers and array contents beyond the first element are never included.
    static func shape(of value: Any, depth: Int = 0) -> String {
        switch value {
        case let object as [String: Any]:
            guard depth < 4 else { return "{…}" }
            let fields = object.keys.sorted().map { key -> String in
                // Discriminators are protocol vocabulary, not account data.
                if ["type", "subtype"].contains(key), let tag = object[key] as? String { return "\(key):\"\(tag)\"" }
                return "\(key):\(shape(of: object[key]!, depth: depth + 1))"
            }
            return "{" + fields.joined(separator: ",") + "}"
        case let array as [Any]:
            guard let first = array.first else { return "[]" }
            return "[\(array.count)×\(shape(of: first, depth: depth + 1))]"
        case is NSNull: return "null"
        case let number as NSNumber: return CFGetTypeID(number) == CFBooleanGetTypeID() ? "bool" : "number"
        case is String: return "string"
        default: return "?"
        }
    }

    private func pathExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }
}
