import Combine
import Foundation

/// The second account's config folder, shared by its store and the probe closure.
public final class ClaudeConfigFolder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URL?

    public init(_ url: URL? = nil) { stored = url }

    public var url: URL? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Single-slot scheduler for one Claude account's row. Owns its own timer and task and holds no
/// reference to `CodexUsageStore`, `ThreadStore` or the other Claude account's store, so a
/// Claude failure or stall cannot touch them.
@MainActor
public final class ClaudeUsageStore: ObservableObject {
    public typealias Probe = @Sendable () async throws -> ClaudeUsageReading
    /// Read-only setup metadata; nil fields mean not determined.
    public struct Setup: Equatable, Sendable {
        public var configExists: Bool?
        public var executableExists: Bool?

        public init(configExists: Bool? = nil, executableExists: Bool? = nil) {
            self.configExists = configExists
            self.executableExists = executableExists
        }
    }
    public typealias SetupCheck = @Sendable () -> Setup

    @Published public private(set) var row = ClaudeUsageRow()
    @Published public private(set) var setup = Setup()
    /// Set after unexpected model activity. Automatic, panel-open and unified refreshes skip the
    /// probe; only an explicit Claude retry (`refresh()`) clears it.
    @Published public private(set) var isPausedAfterActivity = false
    /// Automatic refresh interval (D2: 5, 10, 15 or 30 min). Changing it never probes immediately.
    public var cadence: TimeInterval = 300
    public let account: ClaudeAccountID
    /// The account's on/off setting (B49, CA3). The default account starts on, the second off.
    @Published public private(set) var isEnabled: Bool
    /// The second account's config folder; nil for the default account.
    public var configDirectory: URL? {
        get { configFolder.url }
        set { configFolder.url = newValue }
    }
    private let configFolder: ClaudeConfigFolder
    /// Identity of the last row cleared by `reset()`, so history from another login is replaced.
    private var resetIdentity: String??

    private let clock: @Sendable () -> ContinuousClock.Instant
    private let wallClock: @Sendable () -> Date
    private let probe: Probe
    private let terminationCleanup: @Sendable () -> Void
    let history: QuotaHistory?
    private let lastUsage: LastUsageCache?
    private var didSeedFromCache = false
    private let setupCheck: SetupCheck
    private var lastAttempt: ContinuousClock.Instant?
    private var lastSuccess: ContinuousClock.Instant?
    private var lastSetupSkip: ContinuousClock.Instant?
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?
    private var timer: DispatchSourceTimer?
    private var isRunning = false
    private var isTerminating = false

    public convenience init(
        account: ClaudeAccountID = .claude,
        probeObject: ClaudeUsageProbe = ClaudeUsageProbe(),
        history: QuotaHistory? = nil,
        lastUsage: LastUsageCache? = nil
    ) {
        let continuousClock = ContinuousClock()
        let userHome = FileManager.default.homeDirectoryForCurrentUser
        let folder = ClaudeConfigFolder()
        switch account {
        case .claude:
            self.init(
                clock: { continuousClock.now },
                probe: { try await probeObject.read() },
                terminationCleanup: probeObject.stopForTermination,
                setupCheck: {
                    Setup(
                        configExists: UsageSetupCheck.claudeConfigExists(userHome: userHome),
                        executableExists: UsageSetupCheck.claudeExecutableExists(userHome: userHome)
                    )
                },
                history: history,
                lastUsage: lastUsage
            )
        case .claude2:
            self.init(
                account: .claude2,
                configFolder: folder,
                clock: { continuousClock.now },
                probe: {
                    // No folder configured yet reads as missing, never as the default account.
                    guard let url = folder.url else { throw ClaudeUsageError.configFolderMissing }
                    return try await probeObject.read(configDirectory: url)
                },
                terminationCleanup: probeObject.stopForTermination,
                setupCheck: { Setup(configExists: folder.url.map(UsageSetupCheck.directoryExists) ?? false) },
                history: history,
                lastUsage: lastUsage
            )
        }
    }

    /// The default `setupCheck` determines nothing, so it never skips a probe.
    public init(
        account: ClaudeAccountID = .claude,
        configFolder: ClaudeConfigFolder = ClaudeConfigFolder(),
        clock: @escaping @Sendable () -> ContinuousClock.Instant,
        wallClock: @escaping @Sendable () -> Date = Date.init,
        probe: @escaping Probe,
        terminationCleanup: @escaping @Sendable () -> Void = {},
        setupCheck: @escaping SetupCheck = { Setup() },
        history: QuotaHistory? = nil,
        lastUsage: LastUsageCache? = nil
    ) {
        self.account = account
        self.configFolder = configFolder
        self.isEnabled = account == .claude
        self.clock = clock
        self.wallClock = wallClock
        self.probe = probe
        self.terminationCleanup = terminationCleanup
        self.history = history
        self.lastUsage = lastUsage
        self.setupCheck = setupCheck
    }

    public var availability: UsageAvailability {
        switch account {
        case .claude:
            !isEnabled ? .notSetUp : UsageAvailability.claude(
                row, isPaused: isPausedAfterActivity,
                configExists: setup.configExists, executableExists: setup.executableExists
            )
        case .claude2:
            UsageAvailability.claude2(
                row, isPaused: isPausedAfterActivity, enabled: isEnabled, folderExists: setup.configExists
            )
        }
    }

    /// The setting turned on or off. Off stops and clears the row; the caller starts the store
    /// when it turns on.
    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if !enabled {
            stop()
            reset()
        }
    }

    /// Clears the row, success and cooldown state (folder change or disable) and cancels any
    /// probe in flight. A running store probes again on its next timer tick.
    public func reset() {
        generation &+= 1
        task?.cancel()
        task = nil
        if let snapshot = row.snapshot, !row.isCached {
            resetIdentity = .some(ClaudeUsageRow.identity(email: snapshot.email, organization: snapshot.organization))
        }
        row = ClaudeUsageRow()
        lastUsage?.remove(account.rawValue)
        setup = Setup()
        isPausedAfterActivity = false
        lastAttempt = nil
        lastSuccess = nil
        lastSetupSkip = nil
    }

    /// Re-reads setup metadata without probing.
    public func checkSetup() {
        let current = setupCheck()
        if setup != current { setup = current }
    }

    /// Time left on the 15 s cooldown; nil when none applies.
    public var cooldownRemaining: TimeInterval? {
        guard let lastAttempt else { return nil }
        let remaining = 15 - lastAttempt.duration(to: clock()).claudeTimeInterval
        return remaining > 0 ? remaining : nil
    }

    deinit {
        timer?.cancel()
        task?.cancel()
    }

    public func start(scheduleTimer: Bool = true) {
        guard !isRunning, !isTerminating, isEnabled else { return }
        isRunning = true
        seedFromCache()
        refreshIfDue()
        if scheduleTimer { startTimer() }
    }

    /// First start only: with no reading yet, show the last saved limits, marked cached (and so
    /// stale), until the first probe replaces them. Spent windows are dropped.
    private func seedFromCache() {
        guard !didSeedFromCache, let lastUsage else { return }
        didSeedFromCache = true
        guard row.snapshot == nil, let entry = lastUsage.entry(for: account.rawValue)?.live(at: wallClock()) else { return }
        row.snapshot = entry.claudeSnapshot
        row.isCached = true
    }

    public func stop() {
        isRunning = false
        timer?.cancel()
        timer = nil
        generation &+= 1
        task?.cancel()
        task = nil
        row.isRefreshing = false
    }

    public func stopForTermination() {
        guard !isTerminating else { return }
        isTerminating = true
        stop()
        terminationCleanup()
    }

    public func handleWake() {
        guard isRunning, !isTerminating else { return }
        refreshIfDue()
    }

    /// Explicit "Retry Claude": the only path that clears the unexpected-activity pause.
    @discardableResult
    public func refresh() -> Bool {
        if isRunning { checkSetup() }
        guard canRefresh else { return false }
        isPausedAfterActivity = false
        begin()
        return true
    }

    /// User-initiated refresh from panel open or the unified control. Skips a paused row.
    @discardableResult
    public func requestRefresh() -> Bool {
        if isRunning { checkSetup() }
        guard canRequestRefresh else { return false }
        begin()
        return true
    }

    public var canRequestRefresh: Bool { canRefresh && !isPausedAfterActivity }

    /// Wall-clock age of one window, so a retained window shows its own age (D4).
    public func age(of window: UsageWindow) -> TimeInterval { window.age(at: wallClock()) }

    /// Eligible for an explicit probe: set up (or undetermined), idle and past the 15 s cooldown.
    public var canRefresh: Bool {
        guard isRunning, !isTerminating, task == nil, availability.isVisible else { return false }
        guard let lastAttempt else { return true }
        return lastAttempt.duration(to: clock()) >= .seconds(15)
    }

    public var isStale: Bool {
        if row.isCached { return true }
        guard let lastSuccess else { return row.failure != nil }
        let elapsed = lastSuccess.duration(to: clock())
        return row.isStale(elapsedSinceSuccess: elapsed >= .zero ? elapsed.claudeTimeInterval : 0, cadence: cadence)
    }

    /// Whole-account staleness for display; a retained window shows its own age instead.
    public var isAccountStale: Bool {
        if row.isCached { return true }
        guard let lastSuccess else { return row.failure != nil }
        let elapsed = lastSuccess.duration(to: clock())
        return row.isAccountStale(elapsedSinceSuccess: elapsed >= .zero ? elapsed.claudeTimeInterval : 0, cadence: cadence)
    }

    public var age: TimeInterval? {
        if row.isCached, let receivedAt = row.snapshot?.receivedAt { return max(0, wallClock().timeIntervalSince(receivedAt)) }
        guard let lastSuccess else { return nil }
        return max(0, lastSuccess.duration(to: clock()).claudeTimeInterval)
    }

    #if DEBUG
    /// Preview-only: installs a canned row synchronously and marks the store running without a
    /// timer or probe, so a canvas snapshot never races an in-flight fixture read.
    func seedForPreview(
        _ reading: ClaudeUsageReading?, failure: ClaudeUsageError? = nil,
        age: TimeInterval = 0, paused: Bool = false
    ) {
        isRunning = true
        let now = clock()
        if let reading { row.apply(reading) }
        if let failure { row.apply(error: failure) }
        isPausedAfterActivity = paused
        if reading != nil { lastSuccess = now.advanced(by: .seconds(-age)) }
        lastAttempt = now.advanced(by: .seconds(-max(age, 60)))
        checkSetup()
    }
    #endif

    private func startTimer() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.refreshIfDue() }
        timer.resume()
        self.timer = timer
    }

    func refreshIfDue() {
        guard isRunning, !isTerminating, task == nil, !isPausedAfterActivity else { return }
        let now = clock()
        if let lastAttempt, lastAttempt.duration(to: now) < .seconds(cadence) { return }
        if let lastSetupSkip, lastSetupSkip.duration(to: now) < .seconds(cadence) { return }
        checkSetup()
        guard availability.isVisible else {
            lastSetupSkip = now
            return
        }
        begin()
    }

    private func begin() {
        guard isRunning, !isTerminating else { return }
        lastAttempt = clock()
        generation &+= 1
        let current = generation
        row.isRefreshing = true
        let probe = self.probe
        task = Task { [weak self] in
            let result: Result<ClaudeUsageReading, ClaudeUsageError>
            do {
                result = .success(try await probe())
            } catch let error as ClaudeUsageError {
                result = .failure(error)
            } catch is CancellationError {
                result = .failure(.cancelled)
            } catch {
                result = .failure(.protocolFailure)
            }
            guard let self else { return }
            self.finish(generation: current, result: result)
        }
    }

    private func finish(generation finished: UInt64, result: Result<ClaudeUsageReading, ClaudeUsageError>) {
        guard isRunning, !isTerminating, generation == finished else { return }
        task = nil
        switch result {
        case .success(let reading):
            // Cached values carry no identity, so they say nothing about a login change.
            let hadSnapshot = row.snapshot != nil && !row.isCached
            let oldIdentity = row.isCached ? nil : row.snapshot.flatMap { ClaudeUsageRow.identity(email: $0.email, organization: $0.organization) }
            let newIdentity = ClaudeUsageRow.identity(email: reading.account.email, organization: reading.account.organization)
            row.apply(reading)
            if !row.previousAccount {
                let replacing = hadSnapshot ? oldIdentity != newIdentity : resetIdentity.map { $0 != newIdentity } ?? false
                history?.record(reading, slot: account, replacingIdentity: replacing)
                lastUsage?.save(row.snapshot.flatMap(LastUsageCache.Entry.init), for: account.rawValue)
                resetIdentity = nil
                lastSuccess = clock()
            }
        case .failure(let error):
            if error == .unsupportedAccount, let snapshot = row.snapshot, !row.isCached {
                resetIdentity = .some(ClaudeUsageRow.identity(email: snapshot.email, organization: snapshot.organization))
            }
            row.apply(error: error)
            if error == .unexpectedActivity { isPausedAfterActivity = true }
            if error == .unsupportedAccount {
                lastSuccess = nil
                lastUsage?.remove(account.rawValue)
            }
        }
    }
}

private extension Duration {
    var claudeTimeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
