import Foundation

public struct KeepAwakeSettings: Equatable, Sendable {
    public var afterAgentsStop: TimeInterval
    public var unknownRetry: TimeInterval
    public var batteryThreshold: Int
    /// The low battery mode's automatic grace cap; nil while that mode is inactive.
    public var graceCap: TimeInterval?
    /// Manual and timed holds bypass the battery cutoff unless this is set (CL2).
    public var manualHoldsHonorCutoff: Bool

    public init(
        afterAgentsStop: TimeInterval = 5 * 60,
        unknownRetry: TimeInterval = 10 * 60,
        batteryThreshold: Int = 20,
        graceCap: TimeInterval? = nil,
        manualHoldsHonorCutoff: Bool = false
    ) {
        self.afterAgentsStop = afterAgentsStop
        self.unknownRetry = unknownRetry
        self.batteryThreshold = batteryThreshold
        self.graceCap = graceCap
        self.manualHoldsHonorCutoff = manualHoldsHonorCutoff
    }
}

/// The right-now keep-awake hold. Never persisted.
public enum KeepAwakeHold: Equatable, Sendable {
    case automatic
    case untilDismissed
    /// "Until I dismiss" that returns to Automatic when the lid goes closed → open (B40).
    case untilLidOpens
    case until(Date)

    public func extended(by interval: TimeInterval, now: Date) -> Self {
        guard case .until(let until) = self else { return self }
        return .until(max(until, now).addingTimeInterval(interval))
    }
}

/// A one-time "When agents stop" choice. The UI's "Default · N min" is the absence of a choice.
public enum StopChoice: Equatable, Sendable {
    case duration(TimeInterval)
    case dontWait

    public static let availableDurations: [TimeInterval] = [15 * 60, 30 * 60, 60 * 60]
}

public enum StopOverride: Equatable, Sendable {
    case none
    /// Waiting for the next stop, which consumes it.
    case queued(StopChoice)
    /// Used by the current stop. Kept as a consumed marker after expiry until new confirmed work.
    case applied(StopChoice)
}

public struct BatteryReading: Equatable, Sendable {
    public let percent: Int
    public let isOnBatteryPower: Bool

    public init(percent: Int, isOnBatteryPower: Bool) {
        self.percent = percent
        self.isOnBatteryPower = isOnBatteryPower
    }
}

/// In-memory episode state carried between evaluations. Never persisted.
public struct KeepAwakeMemory: Equatable, Sendable {
    /// Confirmed work has been seen and its stop not yet observed.
    public var workPending: Bool
    public var stoppedAt: Date?
    public var stopOverride: StopOverride
    /// The current stop's grace has ended; later setting or choice changes cannot revive it.
    public var stopClosed: Bool
    /// The last effective deadline of the current stop.
    public var stopDeadline: Date?
    /// Earliest deadline the low battery cap has produced for the current stop.
    public var stopCapDeadline: Date?
    public var unknownSince: Date?
    /// Earliest deadline the low battery cap has produced for the current unknown episode.
    public var unknownCapDeadline: Date?

    public init(
        workPending: Bool = false,
        stoppedAt: Date? = nil,
        stopOverride: StopOverride = .none,
        stopClosed: Bool = false,
        stopDeadline: Date? = nil,
        stopCapDeadline: Date? = nil,
        unknownSince: Date? = nil,
        unknownCapDeadline: Date? = nil
    ) {
        self.workPending = workPending
        self.stoppedAt = stoppedAt
        self.stopOverride = stopOverride
        self.stopClosed = stopClosed
        self.stopDeadline = stopDeadline
        self.stopCapDeadline = stopCapDeadline
        self.unknownSince = unknownSince
        self.unknownCapDeadline = unknownCapDeadline
    }

    /// True while the current stop's grace is running.
    public func isStopGraceActive(at now: Date) -> Bool {
        guard stoppedAt != nil, !workPending, !stopClosed else { return false }
        guard let stopDeadline else { return true }
        return now < stopDeadline
    }
}

public enum KeepAwakeReason: Equatable, Sendable {
    case manual
    case untilLidOpens
    case timed(until: Date)
    case working(count: Int)
    /// `waiting` is true when at least one open thread is waiting on the user.
    case stopGrace(until: Date, waiting: Bool)
    case unknownRetry(until: Date)
    case unrecognisedState(count: Int, until: Date)
}

public enum KeepAwakeRelease: Equatable, Sendable {
    case allIdle
    /// The hold-off after an explicit agent sleep request.
    case agentSleep
    case batteryCutoff(percent: Int)
    /// A manual or timed hold set to honor the cutoff; the hold itself stays selected.
    case holdPausedByCutoff(percent: Int)
    case stopGraceExpired
    case unknownExpired
    case unrecognisedExpired(count: Int)
    case noData
}

public struct KeepAwakeDecision: Equatable, Sendable {
    public let hold: Bool
    public let reason: KeepAwakeReason?
    public let release: KeepAwakeRelease?
    public let memory: KeepAwakeMemory

    public static func holding(_ reason: KeepAwakeReason, memory: KeepAwakeMemory) -> Self {
        Self(hold: true, reason: reason, release: nil, memory: memory)
    }

    public static func released(_ release: KeepAwakeRelease, memory: KeepAwakeMemory) -> Self {
        Self(hold: false, reason: nil, release: release, memory: memory)
    }

    public var assertionName: String? {
        switch reason {
        case .manual:
            return "Vigil — until you dismiss it"
        case .untilLidOpens:
            return "Vigil — until the lid opens"
        case .timed:
            return "Vigil — for a set time"
        case .working(let count):
            return "Vigil — \(count) \(count == 1 ? "thread" : "threads") working"
        case .stopGrace(_, let waiting):
            return waiting ? "Vigil — agents stopped, waiting on you" : "Vigil — agents stopped"
        case .unknownRetry:
            return "Vigil — tracking lost, retrying"
        case .unrecognisedState:
            return "Vigil — unrecognised thread state"
        case nil:
            return nil
        }
    }

    public func displayLine(now: Date, settings: KeepAwakeSettings) -> String {
        switch reason {
        case .manual:
            return "Keeping the Mac awake — until you dismiss it"
        case .untilLidOpens:
            return "Keeping the Mac awake — until the lid opens"
        case .timed(let until):
            return "Keeping the Mac awake — for a set time; releasing in \(Self.countdown(until.timeIntervalSince(now)))"
        case .working(let count):
            return "Keeping the Mac awake — \(Self.agents(count)) working"
        case .stopGrace(let until, let waiting):
            let why = waiting ? "agents stopped, waiting on you" : "agents stopped"
            return "Keeping the Mac awake — \(why); releasing in \(Self.countdown(until.timeIntervalSince(now)))"
        case .unknownRetry(let until):
            return "Keeping the Mac awake — tracking lost, retrying; releasing in \(Self.countdown(until.timeIntervalSince(now)))"
        case .unrecognisedState(let count, let until):
            return "Keeping the Mac awake — \(Self.agents(count)) in an unrecognised state; releasing in \(Self.countdown(until.timeIntervalSince(now)))"
        case nil:
            break
        }

        switch release {
        case .allIdle:
            return "Not holding — no agents working; sleep allowed"
        case .agentSleep:
            return "Not holding — sleep requested by an agent"
        case .batteryCutoff(let percent):
            return "Not holding — battery \(percent)%, below the \(settings.batteryThreshold)% cutoff"
        case .holdPausedByCutoff(let percent):
            return "Not holding — battery \(percent)%, below the \(settings.batteryThreshold)% cutoff; manual hold paused"
        case .stopGraceExpired:
            return "Not holding — agents stopped; grace ended"
        case .unknownExpired:
            return "Not holding — tracking lost for more than \(Self.duration(settings.unknownRetry))"
        case .unrecognisedExpired(let count):
            return "Not holding — \(Self.agents(count)) unrecognised for more than \(Self.duration(settings.unknownRetry))"
        case .noData:
            return "Not holding — no confirmed work"
        case nil:
            return "Not holding — no confirmed work"
        }
    }

    private static func agents(_ count: Int) -> String {
        "\(count) \(count == 1 ? "agent" : "agents")"
    }

    private static func countdown(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(ceil(interval)))
        return "\(seconds / 60)m \(seconds % 60)s"
    }

    private static func duration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        if seconds % 60 == 0 {
            return "\(seconds / 60)m"
        }
        return "\(seconds)s"
    }
}

public struct KeepAwakeInputs: Sendable {
    public let threads: [ThreadSummary]
    public let health: ReadHealth
    public let battery: BatteryReading?
    public let hold: KeepAwakeHold
    public let settings: KeepAwakeSettings
    public let now: Date
    public let memory: KeepAwakeMemory

    public init(
        threads: [ThreadSummary],
        health: ReadHealth,
        battery: BatteryReading?,
        hold: KeepAwakeHold,
        settings: KeepAwakeSettings,
        now: Date,
        memory: KeepAwakeMemory
    ) {
        self.threads = threads
        self.health = health
        self.battery = battery
        self.hold = hold
        self.settings = settings
        self.now = now
        self.memory = memory
    }
}

public enum KeepAwakePolicy {
    /// Top-level threads with confirmed work anywhere under them, so the count matches the panel
    /// header, which folds agents into their parent (B50).
    static func workingGroupCount(_ threads: [ThreadSummary]) -> Int {
        let byId = Dictionary(threads.map { ($0.threadId, $0) }, uniquingKeysWith: { a, _ in a })
        func root(_ thread: ThreadSummary) -> String {
            var current = thread
            var seen: Set<String> = [current.threadId]
            while let parent = current.parentThreadId.flatMap({ byId[$0] }), seen.insert(parent.threadId).inserted {
                current = parent
            }
            return current.threadId
        }
        return Set(threads.filter(\.isConfirmedWorking).map(root)).count
    }

    public static func evaluate(_ inputs: KeepAwakeInputs) -> KeepAwakeDecision {
        let now = inputs.now
        let settings = inputs.settings
        let healthy = inputs.health.isHealthy
        let confirmedWorkingCount = healthy ? inputs.threads.filter(\.isConfirmedWorking).count : 0

        // Snoozed threads, and agents under a snoozed parent, are closed: only their confirmed
        // work may still hold the Mac awake.
        let open = StateDeriver.openThreads(inputs.threads)
        let unrecognisedCount = open.filter {
            if case .unknown = $0.state { return true }
            return false
        }.count
        // A working row without a running runtime status can neither prove work nor a stop.
        // Running agent rows (B50) likewise postpone the stop but never start a hold.
        let hasUncorroboratedWorking = inputs.threads.contains(where: \.hasRunningAgentActivity)

        var memory = inputs.memory
        // A wall-clock step backwards never stretches a grace past its setting (B52).
        if let stoppedAt = memory.stoppedAt, stoppedAt > now { memory.stoppedAt = now }
        if let since = memory.unknownSince, since > now { memory.unknownSince = now }

        // Stop tracking runs before precedence so holds and the cutoff cannot hide transitions.
        if healthy && confirmedWorkingCount > 0 {
            memory.workPending = true
            memory.stoppedAt = nil
            memory.stopClosed = false
            memory.stopDeadline = nil
            memory.stopCapDeadline = nil
            if case .applied = memory.stopOverride {
                memory.stopOverride = .none
            }
        } else if healthy, unrecognisedCount == 0, !hasUncorroboratedWorking, memory.workPending {
            memory.stoppedAt = now
            memory.workPending = false
            memory.stopClosed = false
            memory.stopDeadline = nil
            if case .queued(let choice) = memory.stopOverride {
                memory.stopOverride = .applied(choice)
            }
        }

        // The bounded unknown episode: a failed read, or an unrecognised thread with no confirmed work.
        let unknownActive = confirmedWorkingCount == 0 && (!healthy || unrecognisedCount > 0)
        if unknownActive {
            memory.unknownSince = memory.unknownSince ?? now
        } else {
            memory.unknownSince = nil
            memory.unknownCapDeadline = nil
        }
        var unknownDeadline: Date?
        if let since = memory.unknownSince {
            var deadline = since.addingTimeInterval(settings.unknownRetry)
            if let cap = settings.graceCap {
                let capped = since.addingTimeInterval(min(settings.unknownRetry, cap))
                memory.unknownCapDeadline = min(memory.unknownCapDeadline ?? capped, capped)
            }
            if let floor = memory.unknownCapDeadline {
                deadline = min(deadline, floor)
            }
            unknownDeadline = deadline
        }

        // The stop grace's deadline is checked on every tick, even under a hold or the cutoff.
        if let stoppedAt = memory.stoppedAt, !memory.stopClosed {
            if let saved = memory.stopDeadline, now >= saved {
                memory.stopClosed = true
            } else {
                let deadline = stopDeadline(stoppedAt: stoppedAt, settings: settings, memory: &memory)
                memory.stopDeadline = deadline
                if now >= deadline {
                    memory.stopClosed = true
                }
            }
        }

        let cutoffPercent: Int? = inputs.battery.flatMap { battery in
            battery.isOnBatteryPower && battery.percent < settings.batteryThreshold ? battery.percent : nil
        }

        // A hold that honors the cutoff is suppressed, not cleared: its mode and deadline stay.
        switch inputs.hold {
        case .untilDismissed, .untilLidOpens:
            if settings.manualHoldsHonorCutoff, let percent = cutoffPercent {
                return .released(.holdPausedByCutoff(percent: percent), memory: memory)
            }
            return .holding(inputs.hold == .untilLidOpens ? .untilLidOpens : .manual, memory: memory)
        case .until(let until) where now < until:
            if settings.manualHoldsHonorCutoff, let percent = cutoffPercent {
                return .released(.holdPausedByCutoff(percent: percent), memory: memory)
            }
            return .holding(.timed(until: until), memory: memory)
        case .until, .automatic:
            break
        }

        if let percent = cutoffPercent {
            return .released(.batteryCutoff(percent: percent), memory: memory)
        }

        if confirmedWorkingCount > 0 {
            return .holding(.working(count: workingGroupCount(inputs.threads)), memory: memory)
        }

        if let until = unknownDeadline {
            if healthy {
                if now < until {
                    return .holding(.unrecognisedState(count: unrecognisedCount, until: until), memory: memory)
                }
                return .released(.unrecognisedExpired(count: unrecognisedCount), memory: memory)
            }
            if now < until {
                return .holding(.unknownRetry(until: until), memory: memory)
            }
            return .released(.unknownExpired, memory: memory)
        }

        if memory.stoppedAt != nil {
            if !memory.stopClosed, let until = memory.stopDeadline, now < until {
                let waiting = open.contains { $0.state == .waiting }
                return .holding(.stopGrace(until: until, waiting: waiting), memory: memory)
            }
            return .released(.stopGraceExpired, memory: memory)
        }

        // A healthy read may be empty now that idle threads older than a day are skipped.
        if (!healthy && inputs.threads.isEmpty) || open.contains(where: \.hasRunningAgentActivity) {
            return .released(.noData, memory: memory)
        }
        return .released(.allIdle, memory: memory)
    }

    /// Confirmed work running this long gets a "check T3" note; it still holds (BG1, B52).
    public static let staleWorkAfter: TimeInterval = 6 * 3_600

    /// True when a confirmed working thread's running turn started more than 6 h ago, as after a T3 crash.
    /// Background-only work has no running turn, so its earliest first-seen time stands in.
    public static func hasStaleWork(threads: [ThreadSummary], now: Date) -> Bool {
        threads.contains { thread in
            guard thread.isConfirmedWorking,
                  let since = thread.runningSince ?? thread.backgroundFirstSeen.values.min() else { return false }
            return now.timeIntervalSince(since) > staleWorkAfter
        }
    }

    /// Applies a one-time "When agents stop" choice; nil is Default. During an unexpired grace
    /// the choice applies to it (recomputed from the original stop); otherwise it waits for the
    /// next stop. Default clears any choice but never reopens a closed grace.
    public static func choose(_ choice: StopChoice?, memory: KeepAwakeMemory, now: Date) -> KeepAwakeMemory {
        var memory = memory
        guard let choice else {
            memory.stopOverride = .none
            return memory
        }
        memory.stopOverride = memory.isStopGraceActive(at: now) ? .applied(choice) : .queued(choice)
        return memory
    }

    private static func stopDeadline(
        stoppedAt: Date,
        settings: KeepAwakeSettings,
        memory: inout KeepAwakeMemory
    ) -> Date {
        if let cap = settings.graceCap {
            let capped = stoppedAt.addingTimeInterval(min(settings.afterAgentsStop, cap))
            memory.stopCapDeadline = min(memory.stopCapDeadline ?? capped, capped)
        }
        switch memory.stopOverride {
        case .applied(.dontWait):
            return stoppedAt
        case .applied(.duration(let duration)):
            // An explicit choice bypasses the low battery cap.
            return stoppedAt.addingTimeInterval(duration)
        case .none, .queued:
            let deadline = stoppedAt.addingTimeInterval(settings.afterAgentsStop)
            guard let floor = memory.stopCapDeadline else { return deadline }
            return min(deadline, floor)
        }
    }
}
