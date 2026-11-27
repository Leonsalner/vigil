import Combine
import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt

/// CL6: after Vigil lets go with the lid closed, ask macOS once for the clamshell sleep it deferred.
/// Pure: no clocks or system calls. Sensors are read only while armed.
public struct ReleaseSleepRule: Equatable, Sendable {
    public static let idleThreshold: TimeInterval = 120

    public enum State: Equatable, Sendable {
        case idle
        case armed(since: Date)
        case done
    }

    public struct Inputs: Equatable, Sendable {
        public var enabled: Bool
        public var protectionOn: Bool
        /// One-shot: Vigil's closed-lid controller just wrote 0 and read it back after a hold.
        public var released: Bool
        public var holding: Bool
        public var readbackOff: Bool
        public var agentRowsActive: Bool

        public init(enabled: Bool, protectionOn: Bool, released: Bool, holding: Bool, readbackOff: Bool, agentRowsActive: Bool) {
            self.enabled = enabled
            self.protectionOn = protectionOn
            self.released = released
            self.holding = holding
            self.readbackOff = readbackOff
            self.agentRowsActive = agentRowsActive
        }
    }

    public struct Sensors: Equatable, Sendable {
        public var lidClosed: Bool?
        public var externalDisplay: Bool
        public var idleSeconds: TimeInterval

        public init(lidClosed: Bool?, externalDisplay: Bool, idleSeconds: TimeInterval) {
            self.lidClosed = lidClosed
            self.externalDisplay = externalDisplay
            self.idleSeconds = idleSeconds
        }
    }

    public enum Action: Equatable, Sendable {
        case none
        case requestSleep
        case log(String)
    }

    public private(set) var state: State = .idle
    /// The last reason the armed rule waited, so a reason is logged once, not every tick.
    private var waitReason: String?

    public init() {}

    public mutating func reset() {
        state = .idle
        waitReason = nil
    }

    public mutating func step(_ inputs: Inputs, now: Date, sensors: () -> Sensors) -> Action {
        switch state {
        case .idle:
            guard inputs.released, inputs.enabled, inputs.protectionOn, !inputs.holding else { return .none }
            state = .armed(since: now)
            waitReason = nil
            return .log("armed")
        case .done:
            if inputs.holding || !inputs.enabled || !inputs.protectionOn { reset() }
            return .none
        case .armed:
            if !inputs.enabled { return cancel("setting off") }
            if !inputs.protectionOn { return cancel("protection off") }
            if inputs.holding { return cancel("hold resumed") }
            let sensors = sensors()
            if sensors.lidClosed == false { return cancel("lid open") }
            let reason: String? =
                if sensors.lidClosed == nil { "lid state unreadable" }
                else if sensors.externalDisplay { "external display" }
                else if !inputs.readbackOff { "sleep still disabled" }
                else if inputs.agentRowsActive { "agents running" }
                else if sensors.idleSeconds < Self.idleThreshold { "user active" }
                else { nil }
            guard let reason else {
                state = .done
                waitReason = nil
                return .requestSleep
            }
            guard reason != waitReason else { return .none }
            waitReason = reason
            return .log("waiting: \(reason)")
        }
    }

    private mutating func cancel(_ reason: String) -> Action {
        reset()
        return .log("cancelled: \(reason)")
    }
}

/// PS1: after Vigil's Automatic release following finished work, with the lid open, ask macOS once
/// to sleep when the user is away and every screen is already off. Pure: time comes in as `now`
/// (logged state) and `uptime` (a monotonic clock that measures time away; B52).
public struct AfterWorkSleepRule: Equatable, Sendable {
    public static let idleThreshold: TimeInterval = 120

    public enum State: Equatable, Sendable {
        case idle
        case armed(since: Date)
        case done
    }

    public struct Inputs: Equatable, Sendable {
        public var enabled: Bool
        /// One tick: holding for work or its stop grace, then released because the grace ended.
        public var finishedRelease: Bool
        public var holding: Bool
        /// Any confirmed work cancels, even when the battery cutoff keeps it from holding.
        public var confirmedWork: Bool
        /// This evaluation installs a successful T3 read. Only such a tick may request sleep.
        public var freshRead: Bool
        public var readbackOff: Bool
        public var threadBlocker: String?
        /// A sleep request (CL6 or PS1) was already made since the last hold.
        public var alreadyRequested: Bool
        /// PS1a, one tick: an eligible timed-hold expiry reached Automatic's release. Arms even with PS1 off.
        public var holdEndRelease: Bool

        public init(enabled: Bool, finishedRelease: Bool, holding: Bool, confirmedWork: Bool, freshRead: Bool,
                    readbackOff: Bool, threadBlocker: String?, alreadyRequested: Bool, holdEndRelease: Bool = false) {
            self.enabled = enabled
            self.finishedRelease = finishedRelease
            self.holding = holding
            self.confirmedWork = confirmedWork
            self.freshRead = freshRead
            self.readbackOff = readbackOff
            self.threadBlocker = threadBlocker
            self.alreadyRequested = alreadyRequested
            self.holdEndRelease = holdEndRelease
        }
    }

    /// What armed the rule. It cancels on a setting change only when no source remains.
    public enum Source: Hashable, Sendable {
        case finishedWork
        case holdEnd
    }

    /// Read lazily, only when needed, in this order.
    public struct Probes {
        public var idleSeconds: () -> TimeInterval
        public var lidClosed: () -> Bool?
        public var displaysAsleep: () -> Bool?
        public var audioActive: () -> Bool?

        public init(idleSeconds: @escaping () -> TimeInterval, lidClosed: @escaping () -> Bool?,
                    displaysAsleep: @escaping () -> Bool?, audioActive: @escaping () -> Bool?) {
            self.idleSeconds = idleSeconds
            self.lidClosed = lidClosed
            self.displaysAsleep = displaysAsleep
            self.audioActive = audioActive
        }
    }

    public typealias Action = ReleaseSleepRule.Action

    public private(set) var state: State = .idle
    /// Every source that armed the current `.armed` state; empty otherwise.
    public private(set) var sources: Set<Source> = []
    private var waitReason: String?
    /// The monotonic clock at arming; a wall-clock step cannot hide input after arming.
    private var armedUptime: TimeInterval = 0

    public init() {}

    public mutating func reset() {
        state = .idle
        sources = []
        waitReason = nil
    }

    /// PS1a's authorization went away: drop the hold-end source, cancelling only if no other source armed it.
    public mutating func revokeHoldEnd(_ reason: String) -> Action? {
        guard case .armed = state, sources.contains(.holdEnd) else { return nil }
        sources.remove(.holdEnd)
        return sources.isEmpty ? cancel(reason) : .log("hold end no longer arms it: \(reason)")
    }

    public mutating func step(_ inputs: Inputs, now: Date, uptime: TimeInterval, probes: Probes) -> Action {
        if case .done = state {
            if inputs.holding { reset() }
            guard inputs.finishedRelease || inputs.holdEndRelease else { return .none }
            reset()
        }
        switch state {
        case .idle, .done:
            let byWork = inputs.finishedRelease && inputs.enabled
            guard byWork || inputs.holdEndRelease, !inputs.holding else { return .none }
            let idle = probes.idleSeconds()
            guard idle >= Self.idleThreshold else { return .log("not armed: user active") }
            state = .armed(since: now)
            sources = []
            if byWork { sources.insert(.finishedWork) }
            if inputs.holdEndRelease { sources.insert(.holdEnd) }
            armedUptime = uptime
            waitReason = nil
            let by = switch (byWork, inputs.holdEndRelease) {
            case (true, true): "armed by finished work and hold end"
            case (false, true): "armed by hold end"
            default: "armed"
            }
            return .log("\(by) (idle \(Int(idle)) s)")
        case .armed:
            if inputs.holdEndRelease { sources.insert(.holdEnd) }
            if !inputs.enabled { sources.remove(.finishedWork) }
            if sources.isEmpty { return cancel("setting off") }
            if inputs.holding { return cancel("hold resumed") }
            if inputs.confirmedWork { return cancel("work resumed") }
            if inputs.alreadyRequested {
                reset()
                state = .done
                return .log("done: sleep already requested")
            }
            let away = uptime - armedUptime
            if probes.idleSeconds() < away { return cancel("user active") }
            guard inputs.freshRead else { return .none }
            let reason: String? = {
                switch probes.lidClosed() {
                case true?: return "lid closed"
                case nil: return "lid state unreadable"
                case false?: break
                }
                if !inputs.readbackOff { return "sleep still disabled" }
                if let blocker = inputs.threadBlocker { return blocker }
                switch probes.displaysAsleep() {
                case false?: return "screen on"
                case nil: return "display state unreadable"
                case true?: break
                }
                switch probes.audioActive() {
                case true?: return "audio active"
                case nil: return "audio state unreadable"
                case false?: return nil
                }
            }()
            if let reason {
                guard reason != waitReason else { return .none }
                waitReason = reason
                return .log("waiting: \(reason)")
            }
            // Input during the probe reads still cancels.
            if probes.idleSeconds() < away { return cancel("user active") }
            reset()
            state = .done
            return .requestSleep
        }
    }

    private mutating func cancel(_ reason: String) -> Action {
        reset()
        return .log("cancelled: \(reason)")
    }

    /// Vigil's own Automatic release after finished work: never launch, quit, cutoff, lost tracking or hold endings.
    public static func isFinishedRelease(previous: KeepAwakeDecision?, current: KeepAwakeDecision) -> Bool {
        guard let previous, previous.hold, !current.hold, current.release == .stopGraceExpired else { return false }
        switch previous.reason {
        case .working?, .stopGrace?: return true
        default: return false
        }
    }

    /// The first thread condition that keeps PS1 waiting. Snoozing never hides waiting or unknown threads here.
    /// `waitingBlocks` is false for an agent's own sleep request (1.1 phase 2).
    public static func threadBlocker(threads: [ThreadSummary], health: ReadHealth, waitingBlocks: Bool = true) -> String? {
        if !health.isHealthy { return "T3 read unhealthy" }
        if threads.contains(where: { $0.isConfirmedWorking || $0.backgroundWorkCount > 0 }) { return "agent working" }
        if threads.contains(where: \.hasRunningAgentActivity) { return "agents running" }
        if waitingBlocks, threads.contains(where: { $0.state == .waiting }) { return "agent waiting" }
        if threads.contains(where: { if case .unknown = $0.state { true } else { false } }) { return "agent state unknown" }
        return nil
    }
}

/// PS1a: a timed hold's eligible expiry, carried until Automatic's release lets PS1's rule arm.
/// Pure: the caller decides eligibility (setting or override, freshness, not across a sleep).
public struct HoldEndSleepIntent: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        /// Automatic still holds after the expiry: only the next finished release counts.
        case awaitingFinish(since: TimeInterval)
        /// Automatic released: fires once Vigil's own hold and assertion are gone.
        case awaitingRelease(since: TimeInterval)
    }

    public struct Inputs: Equatable, Sendable {
        /// One tick: an eligible timed hold expired on this evaluation.
        public var holdEnded: Bool
        /// The keep-awake decision holds after this tick's expiry.
        public var decisionHolds: Bool
        public var finishedRelease: Bool
        /// The decision holds or Vigil's assertion is still present.
        public var holding: Bool
        public var confirmedWork: Bool

        public init(holdEnded: Bool, decisionHolds: Bool, finishedRelease: Bool, holding: Bool, confirmedWork: Bool) {
            self.holdEnded = holdEnded
            self.decisionHolds = decisionHolds
            self.finishedRelease = finishedRelease
            self.holding = holding
            self.confirmedWork = confirmedWork
        }
    }

    public private(set) var phase: Phase = .idle {
        didSet { if phase != oldValue { notedAssertion = false } }
    }
    public var isPending: Bool { phase != .idle }
    /// The lingering-assertion wait is logged once per phase.
    private var notedAssertion = false
    /// Confirmed work was absent on some tick since the expiry, so work seen later is new.
    private var workStopped = false

    public init() {}

    /// True when something was pending.
    public mutating func cancel() -> Bool {
        defer { phase = .idle }
        return isPending
    }

    /// One tick. `fire` is true on the tick PS1's rule may arm for the hold end.
    public mutating func step(_ inputs: Inputs, uptime: TimeInterval, idleSeconds: () -> TimeInterval) -> (fire: Bool, log: String?) {
        var log: String?
        if inputs.holdEnded {
            let idle = idleSeconds()
            guard idle >= AfterWorkSleepRule.idleThreshold else {
                phase = .idle
                return (false, "not armed: user active (idle \(Int(idle)) s)")
            }
            phase = inputs.decisionHolds ? .awaitingFinish(since: uptime) : .awaitingRelease(since: uptime)
            workStopped = !inputs.confirmedWork
            if inputs.decisionHolds { log = "pending until agents finish (idle \(Int(idle)) s)" }
        }
        let since: TimeInterval
        switch phase {
        case .idle: return (false, log)
        case .awaitingFinish(let start), .awaitingRelease(let start): since = start
        }
        if idleSeconds() < uptime - since { return drop("user active") }
        if case .awaitingFinish = phase {
            if inputs.confirmedWork, workStopped { return drop("new work") }
            if !inputs.confirmedWork { workStopped = true }
            if inputs.finishedRelease {
                phase = .awaitingRelease(since: since)
            } else if !inputs.decisionHolds {
                return drop("released without finishing")
            } else {
                return (false, log)
            }
        } else if inputs.decisionHolds || inputs.confirmedWork {
            return drop("work resumed")
        }
        if inputs.holding {
            guard !notedAssertion else { return (false, log) }
            notedAssertion = true
            return (false, log ?? "waiting for Vigil's assertion to release")
        }
        phase = .idle
        return (true, log)
    }

    private mutating func drop(_ reason: String) -> (fire: Bool, log: String?) {
        phase = .idle
        return (false, "dropped: \(reason)")
    }
}

@MainActor
public final class ReleaseSleepController: ObservableObject {
    public struct Operations: @unchecked Sendable {
        public var lidClosed: () -> Bool?
        public var externalDisplayActive: () -> Bool
        public var idleSeconds: () -> TimeInterval
        public var sleepNow: () -> Int32
        /// PS1: every online display asleep; nil when unreadable.
        public var displaysAsleep: () -> Bool?
        /// PS1: coreaudiod holds a sleep assertion (audio in or out); nil when unreadable.
        public var audioActive: () -> Bool?
        /// PS1: seconds on a clock that counts sleep but never steps with the wall clock.
        public var uptime: () -> TimeInterval
        /// PS1a: total seconds asleep since boot; growth between two ticks means the Mac slept.
        public var asleepSeconds: () -> TimeInterval

        public init(
            lidClosed: @escaping () -> Bool?,
            externalDisplayActive: @escaping () -> Bool,
            idleSeconds: @escaping () -> TimeInterval,
            sleepNow: @escaping () -> Int32,
            displaysAsleep: @escaping () -> Bool? = { nil },
            audioActive: @escaping () -> Bool? = { nil },
            uptime: @escaping () -> TimeInterval = Operations.monotonicSeconds,
            asleepSeconds: @escaping () -> TimeInterval = Operations.secondsAsleep
        ) {
            self.lidClosed = lidClosed
            self.externalDisplayActive = externalDisplayActive
            self.idleSeconds = idleSeconds
            self.sleepNow = sleepNow
            self.displaysAsleep = displaysAsleep
            self.audioActive = audioActive
            self.uptime = uptime
            self.asleepSeconds = asleepSeconds
        }

        public static func monotonicSeconds() -> TimeInterval {
            TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
        }

        /// On Darwin CLOCK_MONOTONIC counts sleep and CLOCK_UPTIME_RAW does not.
        public static func secondsAsleep() -> TimeInterval {
            let withSleep = TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC))
            let awake = TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
            return max(0, withSleep - awake) / 1_000_000_000
        }

        /// Live sensors and the real sleep request only inside the packaged app; elsewhere an unknown
        /// lid, so the rule never fires under `swift test`.
        public static let `default`: Self =
            NotificationClients.isPackagedApp(bundleID: Bundle.main.bundleIdentifier, path: Bundle.main.bundlePath)
                ? .live : Self(lidClosed: { nil }, externalDisplayActive: { true }, idleSeconds: { 0 }, sleepNow: { -1 },
                             displaysAsleep: { nil }, audioActive: { nil })

        public static let live = Self(
            lidClosed: {
                let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
                guard service != 0 else { return nil }
                defer { IOObjectRelease(service) }
                let value = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
                return value?.takeRetainedValue() as? Bool
            },
            externalDisplayActive: {
                var displays = [CGDirectDisplayID](repeating: 0, count: 16)
                var count: UInt32 = 0
                // An unreadable list counts as external: the safe side never requests sleep.
                guard CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count) == .success else { return true }
                return displays.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
            },
            idleSeconds: {
                // kCGAnyInputEventType is ~0 and is not imported into Swift.
                guard let any = CGEventType(rawValue: ~0) else { return 0 }
                return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
            },
            sleepNow: {
                let connection = IOPMFindPowerManagement(kIOMainPortDefault)
                guard connection != 0 else { return kIOReturnError }
                defer { IOServiceClose(connection) }
                return IOPMSleepSystem(connection)
            },
            displaysAsleep: {
                var displays = [CGDirectDisplayID](repeating: 0, count: 16)
                var count: UInt32 = 0
                guard CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count) == .success, count > 0 else { return nil }
                return displays.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
            },
            audioActive: {
                AwakeBlockers.copyLiveAssertions().map { AwakeBlockers.audioActive($0, name: AwakeBlockers.runningName) }
            }
        )
    }

    /// The IOReturn of a refused request, shown until the next hold. Never retried.
    @Published public private(set) var lastFailure: Int32?
    public private(set) var rule = ReleaseSleepRule()
    public private(set) var afterWork = AfterWorkSleepRule()
    /// PS1a: an eligible timed-hold expiry waiting for Automatic's release.
    public private(set) var holdEnd = HoldEndSleepIntent()
    /// 1.1 phase 2: a sleep request from `vigil sleep`; it takes priority over CL6 and PS1.
    @Published public private(set) var agent = AgentSleepRule()
    /// One sleep request per release across CL6 and PS1; only a hold clears it (never a wake).
    private var requestedThisRelease = false

    private let operations: Operations
    private var seenReleaseCount = 0
    /// A protected release not yet seen on a non-holding tick (e.g. Vigil's assertion release failed once).
    private var pendingRelease = false

    public init(operations: Operations = .default) {
        self.operations = operations
    }

    public func evaluate(
        releaseCount: Int, enabled: Bool, protectionOn: Bool, holding: Bool,
        readbackOff: Bool, agentRowsActive: Bool, now: Date = Date()
    ) {
        if releaseCount != seenReleaseCount { pendingRelease = true }
        seenReleaseCount = releaseCount
        // Keep the edge until a tick that no longer holds, so a lingering assertion cannot consume it (B52).
        let released = pendingRelease && !holding
        if !holding { pendingRelease = false }
        if holding { requestedThisRelease = false }
        if holding, lastFailure != nil { lastFailure = nil }
        let inputs = ReleaseSleepRule.Inputs(
            enabled: enabled, protectionOn: protectionOn, released: released,
            holding: holding, readbackOff: readbackOff, agentRowsActive: agentRowsActive
        )
        let operations = operations
        let action = rule.step(inputs, now: now) {
            ReleaseSleepRule.Sensors(
                lidClosed: operations.lidClosed(),
                externalDisplay: operations.externalDisplayActive(),
                idleSeconds: operations.idleSeconds()
            )
        }
        switch action {
        case .none:
            break
        case .log(let message):
            closedLidLog.notice("release sleep: \(message, privacy: .public)")
        case .requestSleep:
            guard !requestedThisRelease, agent.request == nil else {
                closedLidLog.notice("release sleep: skipped: \(self.agent.request == nil ? "already requested" : "agent request pending", privacy: .public)")
                return
            }
            requestedThisRelease = true
            let result = operations.sleepNow()
            closedLidLog.notice("release sleep: requested (IOReturn \(result, privacy: .public))")
            lastFailure = result == kIOReturnSuccess ? nil : result
        }
    }

    /// PS1 and PS1a, evaluated after CL6 on every keep-awake tick. `holdEnded` is one tick: an eligible
    /// timed hold expired, with `decisionHolds` the decision after it.
    public func evaluateAfterWork(
        enabled: Bool, finishedRelease: Bool, holding: Bool, confirmedWork: Bool, freshRead: Bool,
        readbackOff: Bool, threadBlocker: String?, holdEnded: Bool = false, decisionHolds: Bool = false, now: Date = Date()
    ) {
        if holding { requestedThisRelease = false }
        if holding, lastFailure != nil { lastFailure = nil }
        let uptime = operations.uptime()
        let intent = holdEnd.step(
            .init(holdEnded: holdEnded, decisionHolds: decisionHolds, finishedRelease: finishedRelease,
                  holding: holding, confirmedWork: confirmedWork),
            uptime: uptime, idleSeconds: operations.idleSeconds)
        if let message = intent.log { holdEndLog(message) }
        let inputs = AfterWorkSleepRule.Inputs(
            enabled: enabled, finishedRelease: finishedRelease, holding: holding, confirmedWork: confirmedWork,
            freshRead: freshRead, readbackOff: readbackOff, threadBlocker: threadBlocker,
            alreadyRequested: requestedThisRelease, holdEndRelease: intent.fire
        )
        let probes = AfterWorkSleepRule.Probes(
            idleSeconds: operations.idleSeconds, lidClosed: operations.lidClosed,
            displaysAsleep: operations.displaysAsleep, audioActive: operations.audioActive
        )
        switch afterWork.step(inputs, now: now, uptime: uptime, probes: probes) {
        case .none:
            break
        case .log(let message):
            closedLidLog.notice("after-work sleep: \(message, privacy: .public)")
        case .requestSleep:
            guard !requestedThisRelease, agent.request == nil else {
                closedLidLog.notice("after-work sleep: skipped: \(self.agent.request == nil ? "already requested" : "agent request pending", privacy: .public)")
                return
            }
            requestedThisRelease = true
            let result = operations.sleepNow()
            closedLidLog.notice("after-work sleep: requested (IOReturn \(result, privacy: .public))")
            lastFailure = result == kIOReturnSuccess ? nil : result
        }
    }

    /// PS1a: total seconds asleep since boot (the store compares two ticks).
    public func secondsAsleep() -> TimeInterval { operations.asleepSeconds() }

    /// PS1a: drop a pending hold-end expiry and the rule's hold-end source; PS1's own arm stays.
    public func cancelHoldEndSleep(_ reason: String) {
        if holdEnd.cancel() { holdEndLog("cancelled: \(reason)") }
        if case .log(let message)? = afterWork.revokeHoldEnd(reason) {
            closedLidLog.notice("after-work sleep: \(message, privacy: .public)")
        }
    }

    func holdEndLog(_ message: String) {
        closedLidLog.notice("after-work sleep: hold end: \(message, privacy: .public)")
    }

    // MARK: - Agent requests (1.1 phase 2)

    public func requestAgentSleep(_ request: AgentSleepRule.Request, now: Date = Date()) {
        let message = agent.request(request, now: now, uptime: operations.uptime())
        agentLog(message)
    }

    public func cancelAgentSleep(_ reason: String) {
        if let message = agent.cancel(reason) { agentLog(message) }
    }

    /// One tick. True when the countdown has ended: the caller releases Vigil's holds, then calls
    /// `performAgentSleep`.
    public func evaluateAgentSleep(enabled: Bool, threads: [ThreadSummary], health: ReadHealth, freshRead: Bool = true,
                                   now: Date = Date()) -> Bool {
        guard agent.request != nil else { return false }
        let inputs = AgentSleepRule.Inputs(enabled: enabled, threads: threads, health: health, freshRead: freshRead)
        switch agent.step(inputs, now: now, uptime: operations.uptime(), idleSeconds: operations.idleSeconds) {
        case .none: return false
        case .log(let message): agentLog(message); return false
        case .requestSleep: return true
        }
    }

    /// Counts as this release's one request, so CL6 and PS1 don't follow it. Never retried.
    public func performAgentSleep(protectionOff: Bool) {
        requestedThisRelease = true
        guard protectionOff else {
            agentLog("not requested: closed-lid protection still on")
            lastFailure = kIOReturnNotPermitted
            return
        }
        let result = operations.sleepNow()
        agentLog("requested (IOReturn \(result))")
        lastFailure = result == kIOReturnSuccess ? nil : result
    }

    private func agentLog(_ message: String) {
        closedLidLog.notice("agent sleep: \(message, privacy: .public)")
    }

    /// Store stop (and quit): forget any armed or agent request.
    public func reset() {
        _ = agent.cancel("quit")
        rule.reset()
        afterWork.reset()
        _ = holdEnd.cancel()
        requestedThisRelease = false
        pendingRelease = false
    }
}
