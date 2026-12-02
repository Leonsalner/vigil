import Combine
import Foundation

public struct DevinUsageRow: Equatable, Sendable {
    /// The accepted winner; kept through later read errors (D4).
    public var reading: DevinUsageReading?
    public var failure: DevinUsageError?
    /// The cache folder exists but holds no usage file yet.
    public var noReading = false
    public var isRefreshing = false

    public init() {}
}

extension DevinUsageError {
    public var displayMessage: String {
        switch self {
        case .unrecognized: "Devin usage format not recognized"
        case .unreadable: "Devin usage cache could not be read"
        case .weeklyNotReported: "Weekly usage not reported"
        }
    }
}

/// DV1: the optional Devin account. Best-effort CLI refresh followed by a read of Devin's cache.
@MainActor
public final class DevinUsageStore: ObservableObject {
    public typealias Read = @Sendable (Date) async -> DevinUsageOutcome
    public typealias Probe = @Sendable () async throws -> Void
    public typealias ClearCache = @Sendable () async -> Void
    /// Read-only setup metadata; nil means not determined.
    public struct Setup: Equatable, Sendable {
        public var folderExists: Bool?

        public init(folderExists: Bool? = nil) {
            self.folderExists = folderExists
        }
    }

    /// A reading this young without a read error is current; older is last known.
    public static let freshFor: TimeInterval = 3_600
    private static let probeInterval: TimeInterval = 60
    /// Only readings first seen within this age of `fetched_at` train history.
    static let historyAge: TimeInterval = 600
    static let historyKey = QuotaKey(provider: "devin", slot: "devin", durationMinutes: 10_080)
    public static let spentMessage = "Weekly reset since the last Devin reading"
    static let expiredMessage = "Last Devin reading expired after 7 days"

    @Published public private(set) var row = DevinUsageRow()
    @Published public private(set) var setup = Setup()
    @Published public private(set) var isEnabled = false
    /// Automatic read interval (D2: 5, 10, 15 or 30 min).
    public var cadence: TimeInterval = 300

    private let clock: @Sendable () -> ContinuousClock.Instant
    private let wallClock: @Sendable () -> Date
    private let read: Read
    private let clearCache: ClearCache
    private let probe: Probe
    private let terminationCleanup: @Sendable () -> Void
    let history: QuotaHistory?
    private let lastUsage: LastUsageCache?
    private var lastAttempt: ContinuousClock.Instant?
    private var lastProbeAttempt: ContinuousClock.Instant?
    private var generation: UInt64 = 0
    /// Bumped by clearHistory, so a read already in flight still updates the row but never history.
    private var historyEpoch: UInt64 = 0
    private var newestSeenAt: Date?
    private var task: Task<Void, Never>?
    private var clearTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var isRunning = false
    private var isTerminating = false

    public convenience init(reader: DevinUsageReader = DevinUsageReader(), history: QuotaHistory? = nil, lastUsage: LastUsageCache? = nil) {
        let probe = DevinUsageProbe(configuration: .init(userHome: reader.userHome))
        self.init(read: { await reader.read(now: $0) }, clearCache: { await reader.clearCache() },
                  probe: probe.refresh, terminationCleanup: probe.stopForTermination, history: history, lastUsage: lastUsage)
    }

    public init(
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        wallClock: @escaping @Sendable () -> Date = Date.init,
        read: @escaping Read,
        clearCache: @escaping ClearCache = {},
        probe: @escaping Probe = {},
        terminationCleanup: @escaping @Sendable () -> Void = {},
        history: QuotaHistory? = nil,
        lastUsage: LastUsageCache? = nil
    ) {
        self.clock = clock
        self.wallClock = wallClock
        self.read = read
        self.clearCache = clearCache
        self.probe = probe
        self.terminationCleanup = terminationCleanup
        self.history = history
        self.lastUsage = lastUsage
    }

    deinit {
        timer?.cancel()
        task?.cancel()
    }

    public var availability: UsageAvailability {
        guard isEnabled else { return .notSetUp }
        return row.reading == nil && setup.folderExists == false ? .notSetUp : .present
    }

    /// The setting turned on or off. Off stops, clears the row, the CU1 entry and the reader's
    /// in-memory parse cache; the caller starts the store when it turns on.
    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if !enabled {
            stop()
            reset()
        }
    }

    private func reset() {
        row = DevinUsageRow()
        setup = Setup()
        lastAttempt = nil
        lastUsage?.remove("devin")
        let clearCache = self.clearCache, pendingClear = clearTask, previous = task
        clearTask = Task {
            await previous?.value
            await pendingClear?.value
            await clearCache()
        }
    }

    public func start(scheduleTimer: Bool = true) {
        guard !isRunning, !isTerminating, isEnabled else { return }
        isRunning = true
        refreshIfDue()
        if scheduleTimer { startTimer() }
    }

    public func stop() {
        isRunning = false
        timer?.cancel()
        timer = nil
        generation &+= 1
        task?.cancel()
        row.isRefreshing = false
    }

    public func stopForTermination() {
        guard !isTerminating else { return }
        isTerminating = true
        stop()
        terminationCleanup()
    }

    /// A wake requests usage immediately, subject to the same probe throttle as manual refresh.
    public func handleWake() {
        requestRefresh()
    }

    /// An idle running store can refresh even when the probe will be skipped or the cache is absent.
    public var canRequestRefresh: Bool {
        isEnabled && isRunning && !isTerminating && !row.isRefreshing
    }

    /// Panel open, unified refresh, Check Again and the CLI share this single flight.
    @discardableResult
    public func requestRefresh() -> Bool {
        guard canRequestRefresh else { return false }
        begin()
        return true
    }

    /// Wall-clock age of the reading from its `fetched_at`.
    public func age(at now: Date? = nil) -> TimeInterval? {
        row.reading.map { max(0, (now ?? wallClock()).timeIntervalSince($0.fetchedAt)) }
    }

    /// Last known: a read error, or a reading over one hour old.
    public func isAccountStale(at now: Date? = nil) -> Bool {
        guard let age = age(at: now) else { return row.failure != nil }
        return row.failure != nil || age > Self.freshFor
    }

    /// The weekly window while its reset has not passed (or, with no reset, for 7 days).
    public func liveWindow(at now: Date? = nil) -> UsageWindow? {
        guard let window = row.reading?.weekly, !LastUsageCache.Window(.weekly, window).isSpent(at: now ?? wallClock()) else { return nil }
        return window
    }

    /// The weekly reset has passed since the reading.
    public func isSpent(at now: Date? = nil) -> Bool {
        row.reading?.weekly != nil && liveWindow(at: now) == nil
    }

    private func startTimer() {
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                self.refreshIfDue()
            }
        }
    }

    func refreshIfDue() {
        guard canRequestRefresh else { return }
        if let lastAttempt, lastAttempt.duration(to: clock()) < .seconds(cadence) { return }
        begin()
    }

    private func begin() {
        lastAttempt = clock()
        generation &+= 1
        let current = generation
        let epoch = historyEpoch
        row.isRefreshing = true
        let read = self.read, probe = self.probe, pending = clearTask, previous = task
        task = Task { [weak self] in
            // A stopped generation may still be cleaning up its process group.
            await previous?.value
            await pending?.value
            guard !Task.isCancelled else { return }
            if self?.takeProbeAttempt() == true { try? await probe() }
            guard !Task.isCancelled, let now = self?.wallClock() else { return }
            let outcome = await read(now)
            self?.finish(generation: current, epoch: epoch, outcome: outcome)
        }
    }

    private func takeProbeAttempt() -> Bool {
        if let age = age(), age < Self.probeInterval { return false }
        let now = clock()
        if let lastProbeAttempt, lastProbeAttempt.duration(to: now) < .seconds(Self.probeInterval) { return false }
        lastProbeAttempt = now
        return true
    }

    private func finish(generation finished: UInt64, epoch: UInt64, outcome: DevinUsageOutcome) {
        guard isRunning, !isTerminating, generation == finished else { return }
        task = nil
        row.isRefreshing = false
        let current = Setup(folderExists: outcome != .notSetUp)
        if setup != current { setup = current }
        row.noReading = outcome == .noReading
        switch outcome {
        case .notSetUp, .noReading:
            // A kept reading stays last known until a reading is accepted again.
            if row.reading == nil { row.failure = nil }
        case .failed(let error):
            row.failure = error
        case .reading(let reading):
            row.failure = nil
            // A tie keeps the current reading.
            guard reading.fetchedAt != row.reading?.fetchedAt else { return }
            accept(reading, epoch: epoch)
        }
    }

    private func accept(_ reading: DevinUsageReading, epoch: UInt64) {
        let isNew = newestSeenAt.map { reading.fetchedAt > $0 } ?? true
        if isNew { newestSeenAt = reading.fetchedAt }
        row.reading = reading
        let now = wallClock()
        if isNew, epoch == historyEpoch, let window = reading.weekly, Self.trainsHistory(window, now: now) {
            history?.record(window, for: Self.historyKey)
        }
        if let window = liveWindow(at: now) {
            lastUsage?.save(.init(receivedAt: reading.fetchedAt, windows: [.init(.weekly, window)]), for: "devin")
        } else {
            lastUsage?.remove("devin")
        }
    }

    /// First seen within 10 minutes of `fetched_at`, with a reported reset inside the window.
    private static func trainsHistory(_ window: UsageWindow, now: Date) -> Bool {
        guard let reset = window.resetsAt, now.timeIntervalSince(window.observedAt) <= historyAge, reset > now else { return false }
        let left = reset.timeIntervalSince(window.observedAt)
        return left > 0 && left <= Double(window.durationMinutes) * 60
    }

    /// Clears Devin's pace, history and forecasts only. A read in flight is no longer recorded.
    public func clearHistory() {
        historyEpoch &+= 1
        history?.clearDevin()
    }
}
