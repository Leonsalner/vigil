import Foundation
import IOKit.pwr_mgt
import Testing
@testable import Vigil

@Suite("Keep-awake policy")
struct KeepAwakePolicyTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let settings = KeepAwakeSettings(afterAgentsStop: 60, unknownRetry: 120, batteryThreshold: 20)
    private let lowBattery = BatteryReading(percent: 5, isOnBatteryPower: true)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    private func thread(
        _ id: String,
        state: ThreadState,
        runtimeStatus: String? = nil,
        runningSince: Date? = nil,
        parent: String? = nil
    ) -> ThreadSummary {
        ThreadSummary(
            threadId: id,
            title: id,
            projectId: nil,
            projectTitle: nil,
            updatedAt: nil,
            snoozedUntil: nil,
            isMuted: false,
            pendingApprovalCount: state == .waiting ? 1 : 0,
            pendingUserInputCount: 0,
            hasActionableProposedPlan: false,
            hasRunning: state == .working,
            runningSince: runningSince,
            hasUnknownTurnState: false,
            state: state,
            observedStateSince: t0,
            runtimeStatus: runtimeStatus,
            parentThreadId: parent
        )
    }

    private func working(_ id: String = "a") -> ThreadSummary { thread(id, state: .working, runtimeStatus: "running") }
    private func idle(_ id: String = "a") -> ThreadSummary { thread(id, state: .idle) }
    private func waiting(_ id: String = "a") -> ThreadSummary { thread(id, state: .waiting) }
    private func unrecognised(_ id: String = "u") -> ThreadSummary { thread(id, state: .unknown(reason: "fixture")) }

    private func evaluate(
        threads: [ThreadSummary],
        health: ReadHealth = .ok(at: Date(timeIntervalSince1970: 1_700_000_000)),
        battery: BatteryReading? = nil,
        hold: KeepAwakeHold = .automatic,
        settings: KeepAwakeSettings? = nil,
        now: Date? = nil,
        memory: KeepAwakeMemory = KeepAwakeMemory()
    ) -> KeepAwakeDecision {
        KeepAwakePolicy.evaluate(
            KeepAwakeInputs(
                threads: threads,
                health: health,
                battery: battery,
                hold: hold,
                settings: settings ?? self.settings,
                now: now ?? t0,
                memory: memory
            )
        )
    }

    /// Confirmed work at `workAt`, then a healthy idle read at `stopAt`.
    private func stopped(
        workAt: TimeInterval = -10,
        stopAt: TimeInterval = 0,
        settings: KeepAwakeSettings? = nil,
        memory: KeepAwakeMemory = KeepAwakeMemory()
    ) -> KeepAwakeDecision {
        let work = evaluate(threads: [working()], settings: settings, now: at(workAt), memory: memory)
        return evaluate(threads: [idle()], settings: settings, now: at(stopAt), memory: work.memory)
    }

    @Test("Extension uses the supplied interval and later of the deadline or action time")
    func extendTimedHold() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(KeepAwakeHold.until(now.addingTimeInterval(600)).extended(by: 120, now: now) == .until(now.addingTimeInterval(720)))
        #expect(KeepAwakeHold.until(now).extended(by: 900, now: now) == .until(now.addingTimeInterval(900)))
        #expect(KeepAwakeHold.until(now.addingTimeInterval(-60)).extended(by: 900, now: now) == .until(now.addingTimeInterval(900)))
        #expect(KeepAwakeHold.automatic.extended(by: 900, now: now) == .automatic)
        #expect(KeepAwakeHold.untilDismissed.extended(by: 900, now: now) == .untilDismissed)
    }

    @Test("Confirmed working requires healthy tracking and running runtime status, with no age cap")
    func confirmedWorking() {
        let old = t0.addingTimeInterval(-7 * 24 * 60 * 60)
        let held = evaluate(threads: [thread("work", state: .working, runtimeStatus: "running", runningSince: old)])
        #expect(held.reason == .working(count: 1))

        // An uncorroborated working row is not idle: it releases as "no confirmed work".
        let stopped = evaluate(threads: [thread("stopped", state: .working, runtimeStatus: "stopped")])
        #expect(stopped.release == .noData)
        #expect(stopped.displayLine(now: t0, settings: settings) == "Not holding — no confirmed work")

        let missing = evaluate(threads: [thread("missing", state: .working)])
        #expect(missing.release == .noData)

        let mixed = evaluate(threads: [
            thread("idle", state: .idle),
            thread("stopped", state: .working, runtimeStatus: "stopped")
        ])
        #expect(mixed.release == .noData)

        let genuinelyIdle = evaluate(threads: [thread("idle", state: .idle)])
        #expect(genuinelyIdle.release == .allIdle)
        // A healthy read with no recent threads is idle, not missing data.
        #expect(evaluate(threads: []).release == .allIdle)

        let stale = evaluate(
            threads: [thread("retained", state: .working, runtimeStatus: "running")],
            health: .stale(lastGood: t0, error: "injected")
        )
        #expect(stale.reason == .unknownRetry(until: t0.addingTimeInterval(120)))
    }

    @Test("Until-dismissed hold wins over battery cutoff and every automatic branch")
    func manualPrecedence() {
        for threads in [[working()], [waiting()], [unrecognised()], [idle()]] {
            let decision = evaluate(threads: threads, battery: lowBattery, hold: .untilDismissed)
            #expect(decision.reason == .manual)
        }
    }

    @Test("Battery cutoff wins automatic paths only below threshold and unreadable battery falls through")
    func batteryPrecedence() {
        let work = [working()]
        #expect(evaluate(threads: work, battery: BatteryReading(percent: 19, isOnBatteryPower: true)).release == .batteryCutoff(percent: 19))
        #expect(evaluate(threads: work, battery: BatteryReading(percent: 20, isOnBatteryPower: true)).reason == .working(count: 1))
        #expect(evaluate(threads: work, battery: BatteryReading(percent: 5, isOnBatteryPower: false)).reason == .working(count: 1))
        #expect(evaluate(threads: work, battery: nil).reason == .working(count: 1))

        let unknown = [unrecognised()]
        #expect(evaluate(threads: unknown, battery: BatteryReading(percent: 10, isOnBatteryPower: true)).release == .batteryCutoff(percent: 10))
    }

    // Rewritten from "Unknown starts once at startup, outranks waiting…": a waiting grace at
    // launch no longer exists, so the unknown episode is shown to outrank the stop instead.
    @Test("Unknown starts once, blocks the stop, persists through healthy unknown, expires, then recovery stops")
    func unknownEpisode() {
        let work = evaluate(threads: [working()], now: at(-10))
        let first = evaluate(threads: [waiting(), unrecognised()], memory: work.memory)
        #expect(first.reason == .unrecognisedState(count: 1, until: at(120)))
        #expect(first.memory.unknownSince == t0)
        #expect(first.memory.stoppedAt == nil)
        #expect(first.memory.workPending)

        let repeated = evaluate(threads: [unrecognised()], now: at(121), memory: first.memory)
        #expect(repeated.release == .unrecognisedExpired(count: 1))
        #expect(repeated.memory.unknownSince == t0)

        let later = evaluate(threads: [unrecognised()], now: at(500), memory: repeated.memory)
        #expect(later.release == .unrecognisedExpired(count: 1))
        #expect(later.memory.unknownSince == t0)

        let recovered = evaluate(threads: [idle()], now: at(501), memory: later.memory)
        #expect(recovered.memory.unknownSince == nil)
        #expect(recovered.memory.stoppedAt == at(501))
        #expect(recovered.reason == .stopGrace(until: at(561), waiting: false))

        let newFailure = evaluate(threads: [unrecognised()], now: at(502), memory: recovered.memory)
        #expect(newFailure.memory.unknownSince == at(502))
    }

    @Test("A wall-clock step backwards caps the remaining grace and unknown retry at their settings")
    func clockBackward() {
        // Stop grace: a small step back keeps the remaining time within the setting.
        let stop = stopped()
        let small = evaluate(threads: [idle()], now: at(-30), memory: stop.memory)
        #expect(small.reason == .stopGrace(until: at(30), waiting: false))
        let big = evaluate(threads: [idle()], now: at(-7_200), memory: stop.memory)
        #expect(big.reason == .stopGrace(until: at(-7_140), waiting: false))
        #expect(evaluate(threads: [idle()], now: at(-7_139), memory: big.memory).release == .stopGraceExpired)
        // A forward step is not stretched: it simply ends the grace early.
        #expect(evaluate(threads: [idle()], now: at(3_600), memory: stop.memory).release == .stopGraceExpired)

        // Unknown retry: the same cap.
        let unknown = evaluate(threads: [unrecognised()], now: at(0))
        #expect(unknown.reason == .unrecognisedState(count: 1, until: at(120)))
        let back = evaluate(threads: [unrecognised()], now: at(-3_600), memory: unknown.memory)
        #expect(back.reason == .unrecognisedState(count: 1, until: at(-3_480)))
        #expect(evaluate(threads: [unrecognised()], now: at(-3_479), memory: back.memory).release == .unrecognisedExpired(count: 1))
    }

    @Test("Unknown outranks an active stop grace; the grace resumes with its original deadline")
    func unknownOutranksStopGrace() {
        let grace = stopped()
        let lost = evaluate(threads: [idle()], health: .stale(lastGood: t0, error: "injected"), now: at(10), memory: grace.memory)
        #expect(lost.reason == .unknownRetry(until: at(130)))
        let back = evaluate(threads: [idle()], now: at(20), memory: lost.memory)
        #expect(back.reason == .stopGrace(until: at(60), waiting: false))
    }

    @Test("Confirmed work outranks a simultaneous unknown thread")
    func workOutranksUnknown() {
        let decision = evaluate(threads: [working("work"), unrecognised()])
        #expect(decision.reason == .working(count: 1))
        // Rewritten: memory now records the pending work; no unknown or stop state is started.
        #expect(decision.memory == KeepAwakeMemory(workPending: true))
    }

    @Test("No grace at launch: a thread already waiting releases as no agents working")
    func noGraceAtLaunch() {
        let first = evaluate(threads: [waiting()])
        #expect(first.release == .allIdle)
        #expect(first.memory.stoppedAt == nil)
        #expect(first.displayLine(now: t0, settings: settings) == "Not holding — no agents working; sleep allowed")
        let later = evaluate(threads: [idle()], now: at(30), memory: first.memory)
        #expect(later.release == .allIdle)
    }

    @Test("Working to finished starts one grace at the stop, then releases")
    func workingToFinished() {
        let stop = stopped()
        #expect(stop.memory.stoppedAt == t0)
        #expect(stop.reason == .stopGrace(until: at(60), waiting: false))
        #expect(stop.displayLine(now: t0, settings: settings) == "Keeping the Mac awake — agents stopped; releasing in 1m 0s")
        #expect(stop.assertionName == "Vigil — agents stopped")
        let before = evaluate(threads: [idle()], now: at(59), memory: stop.memory)
        #expect(before.reason == .stopGrace(until: at(60), waiting: false))
        let expired = evaluate(threads: [idle()], now: at(60), memory: before.memory)
        #expect(expired.release == .stopGraceExpired)
        #expect(expired.displayLine(now: at(60), settings: settings) == "Not holding — agents stopped; grace ended")
    }

    @Test("Working to waiting starts the same single grace, marked waiting")
    func workingToWaiting() {
        let work = evaluate(threads: [working()], now: at(-10))
        let stop = evaluate(threads: [waiting()], memory: work.memory)
        #expect(stop.reason == .stopGrace(until: at(60), waiting: true))
        #expect(stop.displayLine(now: t0, settings: settings) == "Keeping the Mac awake — agents stopped, waiting on you; releasing in 1m 0s")
    }

    @Test("Switching between waiting and finished never restarts the grace")
    func waitingFinishedFlap() {
        var memory = stopped().memory
        for (offset, threads) in [(10.0, [waiting()]), (20, [idle()]), (30, [waiting()]), (40, [idle()])] {
            let decision = evaluate(threads: threads, now: at(offset), memory: memory)
            #expect(decision.memory.stoppedAt == t0)
            #expect(decision.memory.stopDeadline == at(60))
            memory = decision.memory
        }
        #expect(evaluate(threads: [waiting()], now: at(60), memory: memory).release == .stopGraceExpired)
    }

    // Rewritten from "Working and idle clear deadlines; a later waiting episode gets a new
    // anchor": a later stop, not a later waiting read, gets the new anchor.
    @Test("New confirmed work cancels the grace and the next stop anchors fresh")
    func newWorkCancelsGrace() {
        let stop = stopped()
        let work = evaluate(threads: [working()], now: at(30), memory: stop.memory)
        #expect(work.reason == .working(count: 1))
        #expect(work.memory.stoppedAt == nil)
        #expect(work.memory.stopDeadline == nil)
        let idleAgain = evaluate(threads: [idle()], now: at(50), memory: work.memory)
        #expect(idleAgain.memory.stoppedAt == at(50))
        #expect(idleAgain.reason == .stopGrace(until: at(110), waiting: false))
    }

    @Test("With two workers, one stopping is not a stop; the last one is")
    func twoWorkers() {
        let both = evaluate(threads: [working("a"), working("b")], now: at(-10))
        let one = evaluate(threads: [idle("a"), working("b")], memory: both.memory)
        #expect(one.reason == .working(count: 1))
        #expect(one.memory.stoppedAt == nil)
        let none = evaluate(threads: [idle("a"), waiting("b")], now: at(30), memory: one.memory)
        #expect(none.memory.stoppedAt == at(30))
        #expect(none.reason == .stopGrace(until: at(90), waiting: true))
    }

    @Test("An unhealthy read between work and zero is not a stop; the first healthy zero read is")
    func unhealthyGapRecovery() {
        let work = evaluate(threads: [working()], now: at(-10))
        let lost = evaluate(threads: [idle()], health: .stale(lastGood: at(-10), error: "injected"), now: at(5), memory: work.memory)
        #expect(lost.reason == .unknownRetry(until: at(125)))
        #expect(lost.memory.stoppedAt == nil)
        #expect(lost.memory.workPending)
        let recovered = evaluate(threads: [idle()], now: at(30), memory: lost.memory)
        #expect(recovered.memory.stoppedAt == at(30))
        #expect(recovered.reason == .stopGrace(until: at(90), waiting: false))
    }

    @Test("An unrecognised open thread at zero confirmed blocks the stop until it resolves")
    func unrecognisedBlocksStop() {
        let work = evaluate(threads: [working()], now: at(-10))
        let blocked = evaluate(threads: [idle(), unrecognised()], memory: work.memory)
        #expect(blocked.reason == .unrecognisedState(count: 1, until: at(120)))
        #expect(blocked.memory.stoppedAt == nil)
        let resolved = evaluate(threads: [idle()], now: at(20), memory: blocked.memory)
        #expect(resolved.memory.stoppedAt == at(20))
        #expect(resolved.reason == .stopGrace(until: at(80), waiting: false))
    }

    @Test("A queued choice is consumed by the next stop, once; the following stop uses the default")
    func queuedChoiceConsumedOnce() {
        let queued = KeepAwakePolicy.choose(.duration(900), memory: KeepAwakeMemory(), now: at(-20))
        #expect(queued.stopOverride == .queued(.duration(900)))
        let stop = stopped(memory: queued)
        #expect(stop.memory.stopOverride == .applied(.duration(900)))
        #expect(stop.reason == .stopGrace(until: at(900), waiting: false))

        let work = evaluate(threads: [working()], now: at(100), memory: stop.memory)
        #expect(work.memory.stopOverride == StopOverride.none)
        let next = evaluate(threads: [idle()], now: at(200), memory: work.memory)
        #expect(next.reason == .stopGrace(until: at(260), waiting: false))
    }

    @Test("A choice made during an active grace recomputes from the original stop; Don't wait releases at once")
    func choiceDuringGrace() {
        let stop = stopped()
        let chosen = KeepAwakePolicy.choose(.duration(1800), memory: stop.memory, now: at(20))
        #expect(chosen.stopOverride == .applied(.duration(1800)))
        let extended = evaluate(threads: [idle()], now: at(20), memory: chosen)
        #expect(extended.reason == .stopGrace(until: at(1800), waiting: false))

        let dontWait = KeepAwakePolicy.choose(.dontWait, memory: extended.memory, now: at(30))
        let released = evaluate(threads: [idle()], now: at(30), memory: dontWait)
        #expect(released.release == .stopGraceExpired)
        #expect(released.memory.stopClosed)
        #expect(released.memory.stopOverride == .applied(.dontWait))
    }

    @Test("A choice queued while working stays queued across evaluations")
    func queuedWhileWorking() {
        var memory = evaluate(threads: [working()]).memory
        memory = KeepAwakePolicy.choose(.duration(1800), memory: memory, now: at(1))
        for offset in [2.0, 3, 4] {
            let decision = evaluate(threads: [working()], now: at(offset), memory: memory)
            #expect(decision.memory.stopOverride == .queued(.duration(1800)))
            memory = decision.memory
        }
    }

    @Test("A stop masked by a hold or the cutoff still consumes the choice; lifting it never restarts the grace")
    func maskedStop() {
        let queued = KeepAwakePolicy.choose(.duration(900), memory: KeepAwakeMemory(), now: at(-20))
        let work = evaluate(threads: [working()], hold: .untilDismissed, now: at(-10), memory: queued)
        let masked = evaluate(threads: [idle()], hold: .untilDismissed, memory: work.memory)
        #expect(masked.reason == .manual)
        #expect(masked.memory.stoppedAt == t0)
        #expect(masked.memory.stopOverride == .applied(.duration(900)))
        let lifted = evaluate(threads: [idle()], now: at(100), memory: masked.memory)
        #expect(lifted.reason == .stopGrace(until: at(900), waiting: false))
        let afterDeadline = evaluate(threads: [idle()], hold: .untilDismissed, now: at(901), memory: lifted.memory)
        #expect(evaluate(threads: [idle()], now: at(902), memory: afterDeadline.memory).release == .stopGraceExpired)

        let cutWork = evaluate(threads: [working()], battery: lowBattery, now: at(-10))
        let cut = evaluate(threads: [idle()], battery: lowBattery, memory: KeepAwakePolicy.choose(.dontWait, memory: cutWork.memory, now: at(-5)))
        #expect(cut.release == .batteryCutoff(percent: 5))
        #expect(cut.memory.stopOverride == .applied(.dontWait))
        #expect(evaluate(threads: [idle()], now: at(1), memory: cut.memory).release == .stopGraceExpired)
    }

    @Test("Default clears a queued or an applied choice")
    func defaultClearsChoice() {
        let queued = KeepAwakePolicy.choose(.duration(900), memory: KeepAwakeMemory(), now: t0)
        #expect(KeepAwakePolicy.choose(nil, memory: queued, now: t0).stopOverride == StopOverride.none)

        let stop = stopped()
        let applied = evaluate(
            threads: [idle()], now: at(10),
            memory: KeepAwakePolicy.choose(.duration(1800), memory: stop.memory, now: at(10))
        )
        #expect(applied.reason == .stopGrace(until: at(1800), waiting: false))
        let reverted = evaluate(threads: [idle()], now: at(20), memory: KeepAwakePolicy.choose(nil, memory: applied.memory, now: at(20)))
        #expect(reverted.memory.stopOverride == StopOverride.none)
        #expect(reverted.reason == .stopGrace(until: at(60), waiting: false))
    }

    @Test("A timed hold holds until its end, ignoring the cutoff, then falls through to automatic")
    func timedHold() {
        let hold = KeepAwakeHold.until(at(3600))
        let held = evaluate(threads: [idle()], battery: lowBattery, hold: hold, now: at(3599))
        #expect(held.reason == .timed(until: at(3600)))
        #expect(held.assertionName == "Vigil — for a set time")
        #expect(held.displayLine(now: at(3599), settings: settings) == "Keeping the Mac awake — for a set time; releasing in 0m 1s")
        #expect(evaluate(threads: [idle()], battery: lowBattery, hold: hold, now: at(3600)).release == .batteryCutoff(percent: 5))
        #expect(evaluate(threads: [working()], hold: hold, now: at(3600)).reason == .working(count: 1))
    }

    @Test("Precedence: hold > cutoff > working > unknown > stop grace > release")
    func precedenceTable() {
        // Hold over cutoff.
        #expect(evaluate(threads: [idle()], battery: lowBattery, hold: .untilDismissed).reason == .manual)
        // Cutoff over working.
        #expect(evaluate(threads: [working()], battery: lowBattery).release == .batteryCutoff(percent: 5))
        // Working over unknown.
        #expect(evaluate(threads: [working(), unrecognised()]).reason == .working(count: 1))
        // Unknown over stop grace.
        let grace = stopped()
        #expect(evaluate(threads: [idle(), unrecognised()], now: at(5), memory: grace.memory).reason == .unrecognisedState(count: 1, until: at(125)))
        // Stop grace over release.
        #expect(evaluate(threads: [idle()], now: at(5), memory: grace.memory).reason == .stopGrace(until: at(60), waiting: false))
        #expect(evaluate(threads: [idle()], now: at(5)).release == .allIdle)
    }

    @Test("Low battery caps the default grace, never an explicit choice, and a cap floor never lengthens")
    func lowBatteryStopCap() {
        let long = KeepAwakeSettings(afterAgentsStop: 300, unknownRetry: 120, batteryThreshold: 20)
        var capped = long
        capped.graceCap = 60
        var raised = long
        raised.graceCap = 300

        #expect(stopped(settings: capped).reason == .stopGrace(until: at(60), waiting: false))

        let explicit = stopped(settings: capped, memory: KeepAwakePolicy.choose(.duration(1800), memory: KeepAwakeMemory(), now: at(-20)))
        #expect(explicit.reason == .stopGrace(until: at(1800), waiting: false))
        let defaulted = KeepAwakePolicy.choose(nil, memory: explicit.memory, now: at(30))
        #expect(evaluate(threads: [idle()], settings: long, now: at(30), memory: defaulted).reason == .stopGrace(until: at(60), waiting: false))

        // The cap floor is recorded even while a higher-precedence branch hides the grace.
        let maskedWork = evaluate(threads: [working()], settings: capped, now: at(-10))
        let held = evaluate(threads: [idle()], hold: .untilDismissed, settings: capped, memory: maskedWork.memory)
        #expect(held.reason == .manual)
        #expect(held.memory.stopCapDeadline == at(60))
        #expect(evaluate(threads: [idle()], settings: long, now: at(61), memory: held.memory).release == .stopGraceExpired)
        let cut = evaluate(threads: [idle()], battery: lowBattery, settings: capped, memory: maskedWork.memory)
        #expect(cut.release == .batteryCutoff(percent: 5))
        #expect(cut.memory.stopCapDeadline == at(60))

        let uncapped = stopped(settings: long)
        #expect(uncapped.reason == .stopGrace(until: at(300), waiting: false))
        let activated = evaluate(threads: [idle()], settings: capped, now: at(30), memory: uncapped.memory)
        #expect(activated.reason == .stopGrace(until: at(60), waiting: false))
        let deactivated = evaluate(threads: [idle()], settings: long, now: at(40), memory: activated.memory)
        #expect(deactivated.reason == .stopGrace(until: at(60), waiting: false))
        let raisedCap = evaluate(threads: [idle()], settings: raised, now: at(50), memory: deactivated.memory)
        #expect(raisedCap.reason == .stopGrace(until: at(60), waiting: false))
        let expired = evaluate(threads: [idle()], settings: long, now: at(61), memory: raisedCap.memory)
        #expect(expired.release == .stopGraceExpired)
        #expect(evaluate(threads: [idle()], settings: long, now: at(100), memory: expired.memory).release == .stopGraceExpired)

        // New work starts a genuinely new episode without the old floor.
        let work = evaluate(threads: [working()], settings: long, now: at(200), memory: expired.memory)
        #expect(work.memory.stopCapDeadline == nil)
        #expect(evaluate(threads: [idle()], settings: long, now: at(210), memory: work.memory).reason == .stopGrace(until: at(510), waiting: false))
    }

    @Test("Low battery caps the unknown retry with the same floor; recovery clears it")
    func lowBatteryUnknownCap() {
        var capped = settings
        capped.graceCap = 60
        let lost = ReadHealth.stale(lastGood: t0, error: "injected")
        let first = evaluate(threads: [idle()], health: lost, settings: capped)
        #expect(first.reason == .unknownRetry(until: at(60)))
        let deactivated = evaluate(threads: [idle()], health: lost, now: at(30), memory: first.memory)
        #expect(deactivated.reason == .unknownRetry(until: at(60)))
        var raised = settings
        raised.graceCap = 300
        #expect(evaluate(threads: [idle()], health: lost, settings: raised, now: at(40), memory: deactivated.memory).reason == .unknownRetry(until: at(60)))
        #expect(evaluate(threads: [idle()], health: lost, now: at(61), memory: deactivated.memory).release == .unknownExpired)

        // Activation partway through an unknown episode shortens from its original anchor.
        let uncapped = evaluate(threads: [idle()], health: lost)
        let activated = evaluate(threads: [idle()], health: lost, settings: capped, now: at(30), memory: uncapped.memory)
        #expect(activated.reason == .unknownRetry(until: at(60)))

        // A masked interval still records the floor.
        let masked = evaluate(threads: [idle()], health: lost, hold: .untilDismissed, settings: capped)
        #expect(masked.memory.unknownCapDeadline == at(60))

        let recovered = evaluate(threads: [idle()], now: at(70), memory: deactivated.memory)
        #expect(recovered.memory.unknownSince == nil && recovered.memory.unknownCapDeadline == nil)
        let again = evaluate(threads: [idle()], health: lost, now: at(80), memory: recovered.memory)
        #expect(again.reason == .unknownRetry(until: at(200)))
    }

    @Test("Changing the grace mid-grace recomputes from the stop; after expiry an increase never re-holds")
    func settingChangeMidGrace() {
        let long = KeepAwakeSettings(afterAgentsStop: 300, unknownRetry: 120, batteryThreshold: 20)
        let stop = stopped()
        let extended = evaluate(threads: [idle()], settings: long, now: at(30), memory: stop.memory)
        #expect(extended.reason == .stopGrace(until: at(300), waiting: false))
        let reduced = evaluate(threads: [idle()], now: at(100), memory: extended.memory)
        #expect(reduced.release == .stopGraceExpired)
        #expect(reduced.memory.stopClosed)
        #expect(evaluate(threads: [idle()], settings: long, now: at(110), memory: reduced.memory).release == .stopGraceExpired)

        // An increase applied at the first evaluation after the saved deadline (between ticks
        // or just after wake) does not revive the stop.
        let saved = evaluate(threads: [idle()], now: at(30), memory: stopped().memory)
        #expect(saved.memory.stopDeadline == at(60))
        let late = evaluate(threads: [idle()], settings: long, now: at(65), memory: saved.memory)
        #expect(late.release == .stopGraceExpired)
    }

    @Test("Sleep and wake: an evaluation long after the deadline releases without restarting")
    func sleepWake() {
        let stop = stopped()
        let woke = evaluate(threads: [idle()], now: at(3600), memory: stop.memory)
        #expect(woke.release == .stopGraceExpired)
        #expect(woke.memory.stoppedAt == t0)
    }

    @Test("A short explicit choice that expires before the default stays released and is not reused")
    func shortChoiceExpires() {
        let long = KeepAwakeSettings(afterAgentsStop: 1800, unknownRetry: 120, batteryThreshold: 20)
        let stop = stopped(settings: long)
        let chosen = KeepAwakePolicy.choose(.duration(900), memory: stop.memory, now: at(10))
        let expired = evaluate(threads: [idle()], settings: long, now: at(901), memory: chosen)
        #expect(expired.release == .stopGraceExpired)
        #expect(evaluate(threads: [idle()], settings: long, now: at(1000), memory: expired.memory).release == .stopGraceExpired)

        let defaulted = KeepAwakePolicy.choose(nil, memory: expired.memory, now: at(1000))
        let afterDefault = evaluate(threads: [idle()], settings: long, now: at(1000), memory: defaulted)
        #expect(afterDefault.release == .stopGraceExpired)

        let work = evaluate(threads: [working()], settings: long, now: at(2000), memory: afterDefault.memory)
        let next = evaluate(threads: [idle()], settings: long, now: at(2100), memory: work.memory)
        #expect(next.reason == .stopGrace(until: at(3900), waiting: false))
    }

    @Test("An uncorroborated working row after work keeps the stop pending and releases as no data")
    func uncorroboratedAfterWork() {
        let uncorroborated = thread("a", state: .working, runtimeStatus: "stopped")
        for hold in [KeepAwakeHold.automatic, .untilDismissed] {
            let work = evaluate(threads: [working()], hold: hold, now: at(-10))
            let pending = evaluate(threads: [uncorroborated], hold: hold, memory: work.memory)
            if hold == .automatic {
                #expect(pending.release == .noData)
            } else {
                #expect(pending.reason == .manual)
            }
            #expect(pending.memory.workPending)
            #expect(pending.memory.stoppedAt == nil)
            #expect(pending.memory.unknownSince == nil)

            let stop = evaluate(threads: [waiting()], hold: hold, now: at(20), memory: pending.memory)
            #expect(stop.memory.stoppedAt == at(20))
            let again = evaluate(threads: [idle()], now: at(30), memory: stop.memory)
            #expect(again.reason == .stopGrace(until: at(80), waiting: false))
        }

        let cutWork = evaluate(threads: [working()], battery: lowBattery, now: at(-10))
        let cutPending = evaluate(threads: [uncorroborated], battery: lowBattery, memory: cutWork.memory)
        #expect(cutPending.memory.workPending && cutPending.memory.stoppedAt == nil)
        let cutStop = evaluate(threads: [idle()], battery: lowBattery, now: at(20), memory: cutPending.memory)
        #expect(cutStop.memory.stoppedAt == at(20))
    }

    // Rewritten from "Manual and battery overrides age automatic episode anchors": the same
    // intent, with the until-dismissed hold and a stop anchor instead of a waiting anchor.
    @Test("Holds and the cutoff age automatic episode anchors")
    func overridesAgeAnchors() {
        let work = evaluate(threads: [working()], hold: .untilDismissed, now: at(-10))
        let manual = evaluate(threads: [waiting()], hold: .untilDismissed, memory: work.memory)
        #expect(manual.memory.stoppedAt == t0)
        let afterManual = evaluate(threads: [waiting()], now: at(61), memory: manual.memory)
        #expect(afterManual.release == .stopGraceExpired)

        let battery = evaluate(threads: [unrecognised()], battery: lowBattery)
        #expect(battery.memory.unknownSince == t0)
        let afterBattery = evaluate(
            threads: [unrecognised()],
            battery: BatteryReading(percent: 50, isOnBatteryPower: true),
            now: at(121),
            memory: battery.memory
        )
        #expect(afterBattery.release == .unrecognisedExpired(count: 1))
    }

    @Test("The working count folds agents into their top-level thread")
    func workingCountIsTopLevel() {
        func child(_ id: String, parent: String) -> ThreadSummary {
            thread(id, state: .working, runtimeStatus: "running", parent: parent)
        }
        let threads = [thread("a", state: .working, runtimeStatus: "running"), child("a1", parent: "a"),
                       child("a2", parent: "a1"), thread("b", state: .idle), child("b1", parent: "b"),
                       child("x1", parent: "gone")]
        #expect(evaluate(threads: threads).reason == .working(count: 3))
    }
}

@Suite("Power assertion lifecycle")
@MainActor
struct PowerAssertionControllerTests {
    private final class Recorder {
        var nextID: IOPMAssertionID = 41
        var createResults: [Int32] = []
        var renameResults: [Int32] = []
        var releaseResults: [Int32] = []
        var creates: [String] = []
        var renames: [(IOPMAssertionID, String)] = []
        var releases: [IOPMAssertionID] = []

        var operations: PowerAssertionController.Operations {
            PowerAssertionController.Operations(
                create: { [self] name in
                    creates.append(name)
                    return (createResults.isEmpty ? kIOReturnSuccess : createResults.removeFirst(), nextID)
                },
                rename: { [self] id, name in
                    renames.append((id, name))
                    return renameResults.isEmpty ? kIOReturnSuccess : renameResults.removeFirst()
                },
                release: { [self] id in
                    releases.append(id)
                    return releaseResults.isEmpty ? kIOReturnSuccess : releaseResults.removeFirst()
                }
            )
        }
    }

    @Test("Duplicate holds do not create a second assertion and rename happens in place")
    func noDuplicateAndRenameInPlace() {
        let recorder = Recorder()
        let controller = PowerAssertionController(operations: recorder.operations)
        controller.hold(named: "first")
        controller.hold(named: "first")
        controller.hold(named: "second")

        #expect(recorder.creates == ["first"])
        #expect(recorder.renames.count == 1)
        #expect(recorder.renames.first?.0 == 41)
        #expect(controller.assertionID == 41)
        #expect(controller.assertionName == "second")
    }

    @Test("Create, rename, and release failures retain correct ownership and retry")
    func failuresRetryWithoutDuplicates() {
        let recorder = Recorder()
        recorder.createResults = [kIOReturnError, kIOReturnSuccess]
        recorder.renameResults = [kIOReturnError, kIOReturnSuccess]
        recorder.releaseResults = [kIOReturnError, kIOReturnSuccess]
        let controller = PowerAssertionController(operations: recorder.operations)

        controller.hold(named: "first")
        #expect(controller.assertionID == nil)
        #expect(controller.failure == .create(code: kIOReturnError))
        controller.hold(named: "first")
        #expect(controller.assertionID == 41)

        controller.hold(named: "second")
        #expect(controller.assertionName == "first")
        #expect(controller.assertionID == 41)
        controller.hold(named: "second")
        #expect(controller.assertionName == "second")
        #expect(recorder.creates.count == 2)

        controller.release()
        #expect(controller.assertionID == 41)
        #expect(controller.failure == .release(code: kIOReturnError))
        controller.release()
        #expect(controller.assertionID == nil)
        #expect(recorder.releases == [41, 41])
    }

    @Test("Deinit releases a still-owned assertion")
    func deinitCleanup() {
        let recorder = Recorder()
        var controller: PowerAssertionController? = PowerAssertionController(operations: recorder.operations)
        controller?.hold(named: "held")
        controller = nil
        #expect(recorder.releases == [41])
    }
}

// MARK: - Manual/timed cutoff preference (closed-lid plan Phase 2, CL2)

extension KeepAwakePolicyTests {
    private func honoring(_ settings: KeepAwakeSettings? = nil) -> KeepAwakeSettings {
        var honoring = settings ?? self.settings
        honoring.manualHoldsHonorCutoff = true
        return honoring
    }

    @Test("Manual and timed holds bypass the cutoff by default")
    func manualHoldsBypassByDefault() {
        #expect(KeepAwakeSettings().manualHoldsHonorCutoff == false)
        #expect(evaluate(threads: [idle()], battery: lowBattery, hold: .untilDismissed).reason == .manual)
        #expect(evaluate(threads: [idle()], battery: lowBattery, hold: .until(at(60))).reason == .timed(until: at(60)))
    }

    @Test("Honoring the cutoff pauses manual and timed holds without clearing them")
    func honoredCutoffPausesHolds() {
        let manual = evaluate(threads: [working()], battery: lowBattery, hold: .untilDismissed, settings: honoring())
        #expect(manual.hold == false)
        #expect(manual.release == .holdPausedByCutoff(percent: 5))
        #expect(manual.displayLine(now: t0, settings: honoring())
            == "Not holding — battery 5%, below the 20% cutoff; manual hold paused")
        let timed = evaluate(threads: [idle()], battery: lowBattery, hold: .until(at(60)), settings: honoring())
        #expect(timed.release == .holdPausedByCutoff(percent: 5))
        // Above the cutoff, or on AC, the hold applies as before.
        let charged = BatteryReading(percent: 50, isOnBatteryPower: true)
        #expect(evaluate(threads: [idle()], battery: charged, hold: .untilDismissed, settings: honoring()).reason == .manual)
        let plugged = BatteryReading(percent: 5, isOnBatteryPower: false)
        #expect(evaluate(threads: [idle()], battery: plugged, hold: .until(at(60)), settings: honoring()).reason == .timed(until: at(60)))
        #expect(evaluate(threads: [idle()], battery: nil, hold: .untilDismissed, settings: honoring()).reason == .manual)
    }

    @Test("Exactly at the threshold keeps the existing strict < semantics for both preferences")
    func thresholdBoundary() {
        let at10 = BatteryReading(percent: 10, isOnBatteryPower: true)
        let below = BatteryReading(percent: 9, isOnBatteryPower: true)
        let ten = KeepAwakeSettings(afterAgentsStop: 60, unknownRetry: 120, batteryThreshold: 10)
        #expect(evaluate(threads: [working()], battery: at10, settings: ten).reason == .working(count: 1))
        #expect(evaluate(threads: [working()], battery: below, settings: ten).release == .batteryCutoff(percent: 9))
        #expect(evaluate(threads: [idle()], battery: at10, hold: .untilDismissed, settings: honoring(ten)).reason == .manual)
        #expect(evaluate(threads: [idle()], battery: below, hold: .untilDismissed, settings: honoring(ten)).release
            == .holdPausedByCutoff(percent: 9))
    }

    @Test("A paused hold still records stop and unknown bookkeeping, and resumes when charged")
    func pausedHoldKeepsBookkeeping() {
        let work = evaluate(threads: [working()], battery: lowBattery, hold: .untilDismissed, settings: honoring())
        #expect(work.memory.workPending)
        let stop = evaluate(threads: [idle()], battery: lowBattery, hold: .untilDismissed, settings: honoring(),
                            now: at(10), memory: work.memory)
        #expect(stop.release == .holdPausedByCutoff(percent: 5))
        #expect(stop.memory.stoppedAt == at(10))
        #expect(stop.memory.stopDeadline == at(70))
        let lost = evaluate(threads: [idle()], health: .unavailable(error: "x"), battery: lowBattery, hold: .untilDismissed,
                            settings: honoring(), now: at(20), memory: stop.memory)
        #expect(lost.memory.unknownSince == at(20))
        // Same memory with the preference off is identical: the cutoff check never touches it.
        let bypass = evaluate(threads: [idle()], battery: lowBattery, hold: .untilDismissed, now: at(10), memory: work.memory)
        #expect(bypass.memory == stop.memory)
        let charged = BatteryReading(percent: 80, isOnBatteryPower: true)
        #expect(evaluate(threads: [idle()], battery: charged, hold: .untilDismissed, settings: honoring(),
                         now: at(30), memory: stop.memory).reason == .manual)
    }

    @Test("At timed expiry the honored hold falls through to the existing Automatic behavior")
    func honoredTimedExpiry() {
        let hold = KeepAwakeHold.until(at(3600))
        #expect(evaluate(threads: [idle()], battery: lowBattery, hold: hold, settings: honoring(), now: at(3600)).release
            == .batteryCutoff(percent: 5))
        #expect(evaluate(threads: [working()], hold: hold, settings: honoring(), now: at(3600)).reason == .working(count: 1))
        #expect(evaluate(threads: [idle()], hold: hold, settings: honoring(), now: at(3600)).release == .allIdle)
    }

    // MARK: Delegated agents (B50)

    private func agent(_ id: String, _ base: ThreadSummary, parent: String = "parent", runningAgents: Int = 0) -> ThreadSummary {
        ThreadSummary(
            threadId: id, title: id, projectId: nil, projectTitle: nil, updatedAt: nil, snoozedUntil: nil,
            isMuted: false, pendingApprovalCount: base.pendingApprovalCount, pendingUserInputCount: 0,
            hasActionableProposedPlan: false, hasRunning: base.hasRunning, runningSince: nil,
            hasUnknownTurnState: false, state: base.state, observedStateSince: t0,
            runtimeStatus: base.runtimeStatus, parentThreadId: id == "parent" ? nil : parent,
            runningSubagentCount: runningAgents
        )
    }

    @Test("A working agent holds while its parent is idle")
    func workingAgentHolds() {
        let decision = evaluate(threads: [agent("parent", idle()), agent("child", working())])
        #expect(decision.reason == .working(count: 1))
    }

    @Test("Running agent rows postpone the stop grace but never hold on their own")
    func runningAgentRowsPostpone() {
        let work = evaluate(threads: [working()], now: at(-10))
        let pending = evaluate(threads: [agent("parent", idle(), runningAgents: 1)], now: at(0), memory: work.memory)
        #expect(!pending.hold)
        #expect(pending.release == .noData)
        #expect(pending.memory.workPending && pending.memory.stoppedAt == nil)
        #expect(!evaluate(threads: [agent("parent", idle(), runningAgents: 2)]).hold)

        let stop = evaluate(threads: [agent("parent", idle())], now: at(30), memory: pending.memory)
        #expect(stop.reason == .stopGrace(until: at(90), waiting: false))
    }

    @Test("Finished agents start the agents-stopped grace; one waiting on you starts that grace")
    func finishedAgentsGrace() {
        let work = evaluate(threads: [agent("parent", idle()), agent("child", working())], now: at(-10))
        let done = evaluate(threads: [agent("parent", idle()), agent("child", idle())], now: at(0), memory: work.memory)
        #expect(done.reason == .stopGrace(until: at(60), waiting: false))
        let asks = evaluate(threads: [agent("parent", idle()), agent("child", waiting())], now: at(0), memory: work.memory)
        #expect(asks.reason == .stopGrace(until: at(60), waiting: true))
    }
}

// MARK: - Ended timed hold (closed-lid release sleep plan, item 1)

@MainActor
@Suite("Ended timed hold")
struct EndedTimedHoldTests {
    /// Never started and never reads T3, so Automatic holds only for "tracking lost".
    func makeStore(unknownRetry: TimeInterval) -> ThreadStore {
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 1) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("SleepDisabled 0\n".utf8)) }),
            releaseSleep: ReleaseSleepController(operations: FakeReleaseSleep.inert))
        store.unknownRetry = unknownRetry
        return store
    }

    @Test("Set only when Automatic still holds at expiry; cleared when it releases")
    func setAndCleared() {
        let base = Date()
        let store = makeStore(unknownRetry: 600)
        store.hold = .until(base.addingTimeInterval(120))
        store.evaluateKeepAwake(now: base)
        #expect(store.endedTimedHold == nil)
        store.evaluateKeepAwake(now: base.addingTimeInterval(120))
        let ended = store.endedTimedHold
        #expect(ended?.end == base.addingTimeInterval(120) && ended?.minutes == 2)
        let time = base.addingTimeInterval(120).formatted(date: .omitted, time: .shortened)
        #expect(ended?.summary(decision: store.keepAwakeDecision, now: base.addingTimeInterval(120))
            == "2-min hold ended \(time) · still awake: tracking lost, 8m left")
        store.evaluateKeepAwake(now: base.addingTimeInterval(700))
        #expect(!store.keepAwakeDecision.hold && store.endedTimedHold == nil)

        let released = makeStore(unknownRetry: 120)
        released.hold = .until(base.addingTimeInterval(300))
        released.evaluateKeepAwake(now: base)
        released.evaluateKeepAwake(now: base.addingTimeInterval(300))
        #expect(released.hold == .automatic && released.endedTimedHold == nil)
    }

    @Test("Extensions keep the start; picking any hold clears the note")
    func extensionAndNewHold() {
        let base = Date()
        let store = makeStore(unknownRetry: 1_800)
        store.hold = .until(base.addingTimeInterval(120))
        store.evaluateKeepAwake(now: base)
        store.extendHold(by: 900, now: base)
        store.evaluateKeepAwake(now: base.addingTimeInterval(1_020))
        #expect(store.endedTimedHold?.minutes == 17)
        store.hold = .untilDismissed
        #expect(store.endedTimedHold == nil)
    }

    @Test("Replacing a timed hold restarts the ended-hold count")
    func replacementRestartsCount() {
        let base = Date()
        let store = makeStore(unknownRetry: 7_200)
        store.hold = .until(base.addingTimeInterval(900))
        store.evaluateKeepAwake(now: base)
        store.hold = .until(base.addingTimeInterval(300 + 3_600))
        store.evaluateKeepAwake(now: base.addingTimeInterval(300))
        store.evaluateKeepAwake(now: base.addingTimeInterval(300 + 3_600))
        #expect(store.endedTimedHold?.minutes == 60)
    }

    @Test("The ended-hold note clears 15 minutes after the hold ended")
    func clearsAfterFifteenMinutes() {
        let base = Date()
        let store = makeStore(unknownRetry: 3_600)
        store.hold = .until(base.addingTimeInterval(120))
        store.evaluateKeepAwake(now: base)
        store.evaluateKeepAwake(now: base.addingTimeInterval(120))
        store.evaluateKeepAwake(now: base.addingTimeInterval(120 + 899))
        #expect(store.keepAwakeDecision.hold && store.endedTimedHold != nil)
        store.evaluateKeepAwake(now: base.addingTimeInterval(120 + 900))
        #expect(store.keepAwakeDecision.hold && store.endedTimedHold == nil)
    }

    @Test("Waking from sleep clears the ended-hold note")
    func wakeClearsEndedNote() {
        let base = Date()
        let store = makeStore(unknownRetry: 1_800)
        store.hold = .until(base.addingTimeInterval(120))
        store.evaluateKeepAwake(now: base)
        store.evaluateKeepAwake(now: base.addingTimeInterval(120))
        #expect(store.endedTimedHold != nil)
        store.handleWake()
        #expect(store.endedTimedHold == nil)
    }

    @Test("Tails follow the Automatic reason")
    func tails() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(EndedTimedHold.tail(.working(count: 3), now: now) == "3 agents working")
        #expect(EndedTimedHold.tail(.working(count: 1), now: now) == "1 agent working")
        #expect(EndedTimedHold.tail(.stopGrace(until: now.addingTimeInterval(240), waiting: false), now: now) == "agents stopped, 4m left")
        #expect(EndedTimedHold.tail(.unrecognisedState(count: 1, until: now.addingTimeInterval(60)), now: now) == "tracking lost, 1m left")
        #expect(EndedTimedHold(start: now, end: now.addingTimeInterval(1_800)).minutes == 30)
    }
}
