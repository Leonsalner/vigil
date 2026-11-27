import VigilCLICore
import Combine
import Foundation

@MainActor
public final class AntigravityUsageStore: ObservableObject {
    public typealias Probe = @Sendable () async throws -> AntigravityUsageReading
    /// Read-only setup metadata; nil fields mean not determined.
    public struct Setup: Equatable, Sendable {
        public var executableExists: Bool?

        public init(executableExists: Bool? = nil) {
            self.executableExists = executableExists
        }
    }
    public typealias SetupCheck = @Sendable () -> Setup

    @Published public private(set) var row = AntigravityUsageRow()
    @Published public private(set) var setup = Setup()
    /// Set after unexpected model activity. Automatic, panel-open and unified refreshes skip the
    /// probe; only an explicit Antigravity retry (`refresh()`) clears it.
    @Published public private(set) var isPausedAfterActivity = false
    /// Automatic refresh interval (D2: 5, 10, 15 or 30 min). Changing it never probes immediately.
    public var cadence: TimeInterval = 300
    @Published public private(set) var isEnabled = false
    @Published public var visibility = AntigravityVisibility() {
        didSet { rewriteVisibleCache() }
    }
    private var bucketGroups: [String: AntigravityLimitGroup] = [:]
    public private(set) var hasReadSinceLaunch = false
    public func isVisible(_ bucket: AntigravityBucket) -> Bool { visibility.includes(bucket.limitGroup) }
    public var visibleBuckets: [AntigravityBucket] { (row.snapshot?.buckets ?? []).filter(isVisible) }
    func group(for id: String) -> AntigravityLimitGroup? {
        if let group = row.snapshot?.buckets.first(where: { $0.id == id })?.limitGroup ?? bucketGroups[id] { return group }
        let fallback = AntigravityBucketPresentation.group(id: id)
        return fallback == .other ? nil : fallback
    }
    public func isBucketVisible(id: String) -> Bool {
        group(for: id).map { visibility.includes($0) } ?? false
    }
    public var hiddenBucketIDs: Set<String> {
        let ids = Set(bucketGroups.keys).union(row.snapshot?.buckets.map(\.id) ?? [])
        return Set(ids.filter { !visibility.includes(group(for: $0) ?? .other) })
    }
    private func remember(_ buckets: [AntigravityBucket]) {
        for bucket in buckets { bucketGroups[bucket.id] = bucket.limitGroup }
    }
    private func rewriteVisibleCache() {
        guard let lastUsage else { return }
        if let snapshot = row.snapshot {
            lastUsage.save(.init(snapshot, visibility: visibility), for: "antigravity")
        } else if let entry = lastUsage.entry(for: "antigravity") {
            remember(entry.antigravity ?? [])
            lastUsage.save(.init(receivedAt: entry.receivedAt, windows: entry.windows, version: entry.version, resets: entry.resets,
                                 antigravity: entry.antigravity?.filter(isVisible)), for: "antigravity")
        }
    }

    private let clock: @Sendable () -> ContinuousClock.Instant
    private let wallClock: @Sendable () -> Date
    private let probe: Probe
    private let terminationCleanup: @Sendable () -> Void
    let history: QuotaHistory?
    private let lastUsage: LastUsageCache?
    private var didSeedFromCache = false
    private let setupCheck: SetupCheck
    private var lastAttempt: ContinuousClock.Instant?
    private var didRetryEarly = false
    private var lastSuccess: ContinuousClock.Instant?
    private var lastSetupSkip: ContinuousClock.Instant?
    private var generation: UInt64 = 0
    /// Bumped by clearHistory, so a probe already in flight still updates the row but never history.
    private var historyEpoch: UInt64 = 0
    private var task: Task<Void, Never>?
    private var timer: DispatchSourceTimer?
    private var isRunning = false
    private var isTerminating = false

    public convenience init(
        probeObject: AntigravityUsageProbe = AntigravityUsageProbe(),
        history: QuotaHistory? = nil, lastUsage: LastUsageCache? = nil
    ) {
        self.init(clock: { ContinuousClock.now }, probe: { try await probeObject.read() },
                  terminationCleanup: probeObject.stopForTermination,
                  setupCheck: { Setup(executableExists: (try? AntigravityUsageProbe.resolve(.init())) != nil) },
                  history: history, lastUsage: lastUsage)
    }

    /// The default `setupCheck` determines nothing, so it never skips a probe.
    public init(
        clock: @escaping @Sendable () -> ContinuousClock.Instant,
        wallClock: @escaping @Sendable () -> Date = Date.init,
        probe: @escaping Probe,
        terminationCleanup: @escaping @Sendable () -> Void = {},
        setupCheck: @escaping SetupCheck = { Setup() },
        history: QuotaHistory? = nil,
        lastUsage: LastUsageCache? = nil
    ) {
        self.clock = clock
        self.wallClock = wallClock
        self.probe = probe
        self.terminationCleanup = terminationCleanup
        self.history = history
        self.lastUsage = lastUsage
        self.setupCheck = setupCheck
    }

    public var availability: UsageAvailability {
        guard isEnabled else { return .notSetUp }
        if row.snapshot != nil || row.failure != nil || isPausedAfterActivity { return .present }
        return setup.executableExists == false ? .notSetUp : setup.executableExists == true ? .present : .checking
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
        row = AntigravityUsageRow()
        bucketGroups.removeAll()
        hasReadSinceLaunch = false
        lastUsage?.remove("antigravity")
        setup = Setup()
        isPausedAfterActivity = false
        lastAttempt = nil
        didRetryEarly = false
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
        let remaining = 15 - lastAttempt.duration(to: clock()).antigravityTimeInterval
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
        guard row.snapshot == nil, let entry = lastUsage.entry(for: "antigravity")?.live(at: wallClock()) else { return }
        row.snapshot = AntigravityUsageReading(buckets: entry.antigravity ?? [], receivedAt: entry.receivedAt)
        remember(row.snapshot?.buckets ?? [])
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

    /// Explicit "Retry Antigravity": the only path that clears the unexpected-activity pause.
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
        if isAccountStale { return true }
        guard lastSuccess != nil, let snapshot = row.snapshot else { return false }
        return visibleBuckets.contains { $0.observedAt < snapshot.receivedAt }
    }

    /// Whole-account staleness for display; a retained window shows its own age instead.
    public var isAccountStale: Bool {
        if row.isCached { return true }
        guard let lastSuccess else { return row.failure != nil }
        let elapsed = lastSuccess.duration(to: clock())
        return row.failure != nil || (elapsed >= .zero ? elapsed.antigravityTimeInterval : 0) > 2 * cadence + 20
    }

    public var age: TimeInterval? {
        if row.isCached, let receivedAt = row.snapshot?.receivedAt { return max(0, wallClock().timeIntervalSince(receivedAt)) }
        guard let lastSuccess else { return nil }
        return max(0, lastSuccess.duration(to: clock()).antigravityTimeInterval)
    }

    #if DEBUG
    /// Preview-only: installs a canned row synchronously and marks the store running without a
    /// timer or probe, so a canvas snapshot never races an in-flight fixture read.
    func seedForPreview(
        _ reading: AntigravityUsageReading?, failure: AntigravityUsageError? = nil,
        age: TimeInterval = 0, paused: Bool = false
    ) {
        isRunning = true
        let now = clock()
        if let reading { remember(reading.buckets); hasReadSinceLaunch = true; row.apply(reading) }
        if let failure { row.failure = failure }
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
        var isEarlyRetry = false
        if let lastAttempt {
            let elapsed = lastAttempt.duration(to: now)
            if elapsed < .seconds(cadence) {
                guard elapsed >= .seconds(60), row.failure == .childExited, !didRetryEarly else { return }
                isEarlyRetry = true
            }
        }
        if let lastSetupSkip, lastSetupSkip.duration(to: now) < .seconds(cadence) { return }
        checkSetup()
        guard availability.isVisible else {
            lastSetupSkip = now
            return
        }
        if isEarlyRetry {
            guard setup.executableExists != false else { return }
            didRetryEarly = true
        }
        begin()
    }

    private func begin() {
        guard isRunning, !isTerminating else { return }
        lastAttempt = clock()
        generation &+= 1
        let current = generation
        let epoch = historyEpoch
        row.isRefreshing = true
        let probe = self.probe
        task = Task { [weak self] in
            let result: Result<AntigravityUsageReading, AntigravityUsageError>
            do {
                result = .success(try await probe())
            } catch let error as AntigravityUsageError {
                result = .failure(error)
            } catch is CancellationError {
                result = .failure(.cancelled)
            } catch {
                result = .failure(.protocolFailure)
            }
            guard let self else { return }
            self.finish(generation: current, epoch: epoch, result: result)
        }
    }

    private func finish(generation finished: UInt64, epoch: UInt64, result: Result<AntigravityUsageReading, AntigravityUsageError>) {
        guard isRunning, !isTerminating, generation == finished else { return }
        task = nil
        switch result {
        case .success(let reading):
            didRetryEarly = false
            remember(reading.buckets)
            hasReadSinceLaunch = true
            row.apply(reading)
            if epoch == historyEpoch { history?.record(reading) }
            lastUsage?.save(row.snapshot.map { LastUsageCache.Entry($0, visibility: visibility) }, for: "antigravity")
            lastSuccess = clock()
        case .failure(let error):
            row.failure = error
            row.isRefreshing = false
            if error == .unexpectedActivity { isPausedAfterActivity = true }
        }
    }

    /// Clears this slot only. A probe in flight keeps running (agy may be refreshing its login),
    /// but its reading is no longer recorded to history.
    public func clearHistory() {
        historyEpoch &+= 1
        bucketGroups.removeAll()
        history?.clearAntigravity()
    }
}

private extension Duration {
    var antigravityTimeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
