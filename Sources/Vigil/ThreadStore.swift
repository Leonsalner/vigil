import Foundation
import Combine

/// A timed hold that ended while Automatic still held the Mac awake.
public struct EndedTimedHold: Equatable, Sendable {
    public let start: Date
    public let end: Date

    public init(start: Date, end: Date) {
        self.start = start
        self.end = end
    }

    /// Whole minutes from the first start; extensions count.
    public var minutes: Int { Int((end.timeIntervalSince(start) / 60).rounded()) }

    /// The line clears this long after the hold ended.
    public static let lifetime: TimeInterval = 15 * 60

    /// "30-min hold ended 10:02 · still awake: 3 agents working".
    public func summary(decision: KeepAwakeDecision, now: Date) -> String {
        let head = "\(minutes)-min hold ended \(end.formatted(date: .omitted, time: .shortened)) · still awake"
        guard let tail = Self.tail(decision.reason, now: now) else { return head }
        return "\(head): \(tail)"
    }

    static func tail(_ reason: KeepAwakeReason?, now: Date) -> String? {
        switch reason {
        case .working(let count): return "\(count) \(count == 1 ? "agent" : "agents") working"
        case .stopGrace(let until, _): return "agents stopped, \(AwakeLine.left(until, now))"
        case .unknownRetry(let until), .unrecognisedState(_, let until): return "tracking lost, \(AwakeLine.left(until, now))"
        case .manual, .untilLidOpens, .timed, nil: return nil
        }
    }
}

@MainActor
public final class ThreadStore: ObservableObject {
    @Published public private(set) var threads: [ThreadSummary] = []
    @Published public private(set) var aggregateState: AggregateState = .unknown
    @Published public private(set) var health: ReadHealth = .unavailable(error: "Initializing...")
    /// The typed reason for the latest failed read; nil after a healthy read or before the first.
    @Published public private(set) var readProblem: T3ReadProblem?
    @Published public var pollInterval: TimeInterval = 2.0 {
        didSet {
            if pollInterval != oldValue {
                restartPollingTimer()
            }
        }
    }
    @Published public private(set) var lastQueryDuration: TimeInterval = 0
    /// The right-now hold. An expired `.until` resets to `.automatic` on the next evaluation.
    @Published public var hold: KeepAwakeHold = .automatic {
        didSet {
            // A new timed hold starts on its first evaluation; only `extendHold` keeps the start.
            if case .until = oldValue, isExtendingHold {} else { timedHoldStart = nil }
            if hold != oldValue { sawLidClosed = false }
            // The user's own hold choice ends the hold-off after an agent sleep request.
            if !isEvaluating, hold != oldValue { agentSleepHoldOffUntil = nil }
            if !isEvaluating { endedTimedHold = nil }
            evaluateIfRunning()
        }
    }
    /// Set when a timed hold ends and Automatic still holds; cleared on release, any hold choice, wake or after 15 min.
    @Published public private(set) var endedTimedHold: EndedTimedHold?
    private var timedHoldStart: Date?
    private var isExtendingHold = false

    /// Adds time to a timed hold. Unlike picking a new hold, the ended-hold count keeps the first start.
    public func extendHold(by seconds: TimeInterval, now: Date = Date()) {
        isExtendingHold = true
        defer { isExtendingHold = false }
        hold = hold.extended(by: seconds, now: now)
    }
    /// B40: the lid has read closed during the current "Until lid opens" hold.
    private var sawLidClosed = false
    /// B40: true when the lid is closed; nil when unreadable (e.g. a desktop Mac).
    private let lidClosed: () -> Bool?
    @Published public var afterAgentsStop: TimeInterval = 5 * 60 {
        didSet { evaluateIfRunning() }
    }
    @Published public var unknownRetry: TimeInterval = 10 * 60 {
        didSet { evaluateIfRunning() }
    }
    @Published public var batteryThreshold = 20 {
        didSet { evaluateIfRunning() }
    }
    /// Manual and timed holds bypass the battery cutoff unless this is set.
    @Published public var manualHoldsHonorCutoff = false {
        didSet { evaluateIfRunning() }
    }
    @Published public var lowBatteryMode: LowBatteryMode = .defaultMode {
        didSet { refreshLowBatteryActive(); evaluateIfRunning() }
    }
    @Published public var lowBatteryGraceCap: TimeInterval = LowBatteryCustom.defaults.graceCap {
        didSet { evaluateIfRunning() }
    }
    /// Recomputed from the battery reading and the mode before every keep-awake evaluation.
    @Published public private(set) var lowBatteryActive = false
    /// CL6: sleep once after Vigil lets go with the lid closed. Mirrored from settings.
    @Published public var releaseSleepEnabled = true
    /// PS1: sleep once agents finish and the screen is off (lid open). Mirrored from settings.
    @Published public var afterWorkSleepEnabled = false
    /// 1.1 phase 2: `vigil sleep` may put the Mac to sleep. Mirrored from settings; off cancels a request.
    @Published public var agentSleepEnabled = false {
        didSet { if !agentSleepEnabled { releaseSleep.cancelAgentSleep("setting off") } }
    }
    /// After an agent sleep request, Vigil holds nothing until a wake or this time passes.
    private var agentSleepHoldOffUntil: Date?
    static let agentSleepHoldOff: TimeInterval = 60
    @Published public private(set) var keepAwakeDecision = KeepAwakeDecision.released(
        .noData,
        memory: KeepAwakeMemory()
    )

    public static let availableIntervals: [TimeInterval] = [1.0, 2.0, 5.0, 10.0]
    public static let availableAfterAgentsStop: [TimeInterval] = [60, 5 * 60, 15 * 60, 30 * 60]
    public static let availableUnknownRetry: [TimeInterval] = [2 * 60, 10 * 60, 30 * 60]
    public static let availableBatteryThresholds = [5, 10, 20, 30, 50]

    private let database: T3Database
    public let powerAssertion: PowerAssertionController
    public let batteryMonitor: BatteryMonitor
    public let closedLid: ClosedLidController
    public let releaseSleep: ReleaseSleepController
    private let databaseQueue = DispatchQueue(label: "com.leon.vigil.database")
    private var isPollInFlight = false
    private var isRunning = false
    private var pollTimer: DispatchSourceTimer?
    private var keepAwakeTimer: DispatchSourceTimer?
    private var uiRefreshTimer: AnyCancellable?

    private var existingSummariesMap: [String: ThreadSummary] = [:]
    private var lastGoodReadDate: Date?
    private var hadReadGap = false
    private var keepAwakeMemory = KeepAwakeMemory()
    /// The previous decision made while running, so stopped-store evaluations never form a PS1 edge.
    private var lastRunningDecision: KeepAwakeDecision?
    private var isEvaluating = false
    private let isLowPowerMode: () -> Bool
    nonisolated(unsafe) private var powerStateObserver: NSObjectProtocol?

    public init(
        database: T3Database = T3Database(),
        powerAssertion: PowerAssertionController = PowerAssertionController(),
        batteryMonitor: BatteryMonitor = BatteryMonitor(),
        closedLid: ClosedLidController = ClosedLidController(),
        releaseSleep: ReleaseSleepController = ReleaseSleepController(),
        isLowPowerMode: @escaping () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled },
        lidClosed: @escaping () -> Bool? = ReleaseSleepController.Operations.default.lidClosed
    ) {
        self.lidClosed = lidClosed
        self.database = database
        self.powerAssertion = powerAssertion
        self.batteryMonitor = batteryMonitor
        self.closedLid = closedLid
        self.releaseSleep = releaseSleep
        self.isLowPowerMode = isLowPowerMode
        startUiRefreshTimer()
        // Posted on an arbitrary thread when macOS Low Power Mode turns on or off.
        powerStateObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.lowPowerModeChanged() }
        }
    }

    private func lowPowerModeChanged() {
        refreshLowBatteryActive()
        evaluateIfRunning()
    }

    deinit {
        pollTimer?.cancel()
        keepAwakeTimer?.cancel()
        if let powerStateObserver { NotificationCenter.default.removeObserver(powerStateObserver) }
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        batteryMonitor.onChange = { [weak self] in
            self?.evaluateKeepAwake()
        }
        batteryMonitor.start()
        closedLid.startTimer()
        startKeepAwakeTimer()
        evaluateKeepAwake()
        restartPollingTimer()
        pollNow()
    }

    public func stop() {
        isRunning = false
        pollTimer?.cancel()
        pollTimer = nil
        keepAwakeTimer?.cancel()
        keepAwakeTimer = nil
        batteryMonitor.stop()
        powerAssertion.release()
        closedLid.stop()
        releaseSleep.reset()
        agentSleepHoldOffUntil = nil
        lastRunningDecision = nil
        databaseQueue.async { [database] in
            database.close()
        }
    }

    public func restartPollingTimer() {
        pollTimer?.cancel()
        pollTimer = nil

        guard isRunning else { return }

        // The timer coordinates polling on the main actor; database work itself is
        // dispatched by performPoll() onto databaseQueue. Scheduling this handler on
        // databaseQueue violates Swift 6 actor isolation at runtime on newer macOS.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let intervalMs = Int(pollInterval * 1000)
        timer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs))
        timer.setEventHandler { [weak self] in
            self?.performPoll()
        }
        timer.resume()
        self.pollTimer = timer
    }

    public func pollNow() {
        performPoll()
    }

    private func startUiRefreshTimer() {
        // Ticks every second to update relative time display
        uiRefreshTimer = Timer.publish(every: 1.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    private func startKeepAwakeTimer() {
        keepAwakeTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.batteryMonitor.refresh()
            self.evaluateKeepAwake()
        }
        timer.resume()
        keepAwakeTimer = timer
    }

    public var keepAwakeSettings: KeepAwakeSettings {
        KeepAwakeSettings(
            afterAgentsStop: afterAgentsStop,
            unknownRetry: unknownRetry,
            batteryThreshold: batteryThreshold,
            graceCap: lowBatteryActive ? lowBatteryGraceCap : nil,
            manualHoldsHonorCutoff: manualHoldsHonorCutoff
        )
    }

    public var keepAwakeDisplayLine: String {
        if let failure = powerAssertion.failure {
            return failure.displayLine
        }
        return keepAwakeDecision.displayLine(now: Date(), settings: keepAwakeSettings)
    }

    /// B40: "Until lid opens" is offered only when the lid can be read.
    public var lidIsReadable: Bool { lidClosed() != nil }

    public func handleWake() {
        agentSleepHoldOffUntil = nil
        // The Mac slept, so "still awake" after an ended hold is no longer true.
        endedTimedHold = nil
        batteryMonitor.refresh()
        // B40: the Mac may have slept before the 1 s tick saw the lid close; an open lid on wake ends the hold.
        if hold == .untilLidOpens, lidClosed() == false { hold = .automatic }
        evaluateKeepAwake()
    }

    /// `freshRead` is true only when this evaluation installs a successful T3 poll result.
    public func evaluateKeepAwake(now: Date = Date(), freshRead: Bool = false) {
        isEvaluating = true
        defer { isEvaluating = false }
        var expired: EndedTimedHold?
        if case .until = hold, timedHoldStart == nil { timedHoldStart = now }
        if case .until(let until) = hold, now >= until {
            expired = EndedTimedHold(start: timedHoldStart ?? until, end: until)
            timedHoldStart = nil
            hold = .automatic
        }
        // B40: closed → open ends the hold; an unreadable lid never does.
        if hold == .untilLidOpens, let closed = lidClosed() {
            if closed {
                sawLidClosed = true
            } else if sawLidClosed {
                hold = .automatic
            }
        }
        refreshLowBatteryActive()
        let decision = KeepAwakePolicy.evaluate(
            KeepAwakeInputs(
                threads: threads,
                health: health,
                battery: batteryMonitor.reading,
                hold: hold,
                settings: keepAwakeSettings,
                now: now,
                memory: keepAwakeMemory
            )
        )
        keepAwakeMemory = decision.memory
        keepAwakeDecision = decision
        if let expired {
            endedTimedHold = decision.hold ? expired : nil
        } else if let ended = endedTimedHold,
                  !decision.hold || now >= ended.end.addingTimeInterval(EndedTimedHold.lifetime) {
            endedTimedHold = nil
        }
        if isRunning {
            if releaseSleep.evaluateAgentSleep(enabled: agentSleepEnabled, threads: threads, health: health,
                                               freshRead: freshRead, now: now) {
                // Let go of everything Vigil holds, check closed-lid protection read back off (CL6), then sleep.
                agentSleepHoldOffUntil = now.addingTimeInterval(Self.agentSleepHoldOff)
                powerAssertion.release()
                closedLid.update(wantsHold: false)
                releaseSleep.performAgentSleep(protectionOff: !closedLid.enabled || closedLid.sleepReadsOff)
            }
            if let until = agentSleepHoldOffUntil, now >= until { agentSleepHoldOffUntil = nil }
            if agentSleepHoldOffUntil != nil {
                keepAwakeDecision = .released(.agentSleep, memory: keepAwakeMemory)
            }
            let holds = decision.hold && agentSleepHoldOffUntil == nil
            if holds { powerAssertion.apply(decision) } else { powerAssertion.release() }
            closedLid.update(wantsHold: holds)
            releaseSleep.evaluate(
                releaseCount: closedLid.releaseCount,
                enabled: releaseSleepEnabled,
                protectionOn: closedLid.enabled,
                holding: holds || powerAssertion.assertionID != nil,
                readbackOff: closedLid.state == .inactive,
                agentRowsActive: threads.contains(where: \.hasRunningAgentActivity),
                now: now
            )
            releaseSleep.evaluateAfterWork(
                enabled: afterWorkSleepEnabled,
                finishedRelease: AfterWorkSleepRule.isFinishedRelease(previous: lastRunningDecision, current: decision),
                holding: holds || powerAssertion.assertionID != nil,
                confirmedWork: threads.contains(where: \.isConfirmedWorking),
                freshRead: freshRead,
                readbackOff: !closedLid.enabled || closedLid.sleepReadsOff,
                threadBlocker: AfterWorkSleepRule.threadBlocker(threads: threads, health: health),
                now: now
            )
            lastRunningDecision = decision
        }
    }

    private func refreshLowBatteryActive() {
        let active = lowBatteryMode.isActive(battery: batteryMonitor.reading, lowPowerMode: isLowPowerMode())
        if active != lowBatteryActive {
            lowBatteryActive = active
        }
    }

    #if DEBUG
    /// Preview-only: installs fixture threads without reading T3. The store is never started,
    /// so no power assertion is applied.
    func seedForPreview(threads: [ThreadSummary], health: ReadHealth, readProblem: T3ReadProblem? = nil, now: Date = Date()) {
        self.threads = StateDeriver.sortSummaries(threads)
        self.health = health
        self.readProblem = health.isHealthy ? nil : (readProblem ?? .unreadable)
        aggregateState = StateDeriver.computeAggregate(summaries: self.threads, health: health)
        evaluateKeepAwake(now: now)
    }
    #endif

    private func evaluateIfRunning() {
        guard isRunning, !isEvaluating else { return }
        evaluateKeepAwake()
    }

    private func performPoll() {
        guard !isPollInFlight else {
            return
        }

        isPollInFlight = true
        let startTime = CFAbsoluteTimeGetCurrent()

        databaseQueue.async { [database, weak self] in
            let fetchResult = Result {
                try database.fetchThreads()
            }
            let duration = CFAbsoluteTimeGetCurrent() - startTime

            Task { @MainActor in
                guard let self = self else { return }
                self.handlePollResult(fetchResult, queryDuration: duration)
                self.isPollInFlight = false
            }
        }
    }

    private func handlePollResult(_ result: Result<[RawThreadRecord], Error>, queryDuration: TimeInterval) {
        self.lastQueryDuration = queryDuration
        let now = Date()

        switch result {
        case .success(let rawRecords):
            var newSummariesMap: [String: ThreadSummary] = [:]
            var summaries: [ThreadSummary] = []

            for record in rawRecords {
                let existing = existingSummariesMap[record.threadId]
                let summary = StateDeriver.deriveSummary(
                    from: record,
                    now: now,
                    existingSummary: existing,
                    hadReadGap: hadReadGap
                )
                newSummariesMap[record.threadId] = summary
                summaries.append(summary)
            }

            self.existingSummariesMap = newSummariesMap
            let sorted = StateDeriver.sortSummaries(summaries)
            self.threads = sorted

            let newHealth = ReadHealth.ok(at: now)
            self.health = newHealth
            self.readProblem = nil
            self.lastGoodReadDate = now
            self.hadReadGap = false
            self.aggregateState = StateDeriver.computeAggregate(summaries: sorted, health: newHealth)

        case .failure(let error):
            self.hadReadGap = true
            let errorMsg = error.localizedDescription
            self.readProblem = T3ReadProblem(error)

            if let lastGood = lastGoodReadDate {
                self.health = .stale(lastGood: lastGood, error: errorMsg)
            } else {
                self.health = .unavailable(error: errorMsg)
            }

            // Failed tracking overrides aggregate to unknown
            self.aggregateState = .unknown
        }

        if case .success = result {
            evaluateKeepAwake(now: now, freshRead: true)
        } else {
            evaluateKeepAwake(now: now)
        }
    }
}
