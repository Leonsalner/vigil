import Foundation
import Testing
@testable import Vigil

/// PS1 against fake sensors; the live sleep request is only exercised by the user's native check.
@MainActor
@Suite("After-work sleep (PS1)")
struct AfterWorkSleepTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let memory = KeepAwakeMemory()

    func fake() -> FakeReleaseSleep {
        let f = FakeReleaseSleep()
        f.lidClosed = false
        return f
    }

    /// One PS1 evaluation `offset` seconds after `now`.
    func tick(_ f: FakeReleaseSleep, at offset: TimeInterval = 1, enabled: Bool = true, finished: Bool = false,
              holding: Bool = false, work: Bool = false, fresh: Bool = true, readbackOff: Bool = true,
              blocker: String? = nil) {
        f.uptime = offset
        f.controller.evaluateAfterWork(
            enabled: enabled, finishedRelease: finished, holding: holding, confirmedWork: work, freshRead: fresh,
            readbackOff: readbackOff, threadBlocker: blocker, now: now.addingTimeInterval(offset))
    }

    /// Arms at `now` (offset 0).
    func arm(_ f: FakeReleaseSleep) {
        tick(f, at: 0, finished: true)
        #expect(f.controller.afterWork.state == .armed(since: now))
    }

    func probeReads(_ f: FakeReleaseSleep) -> Int { f.sensorReads + f.displayReads + f.audioReads }

    func thread(_ state: ThreadState, runtime: String? = nil, muted: Bool = false, subagents: Int = 0) -> ThreadSummary {
        ThreadSummary(
            threadId: UUID().uuidString, title: "t", projectId: nil, projectTitle: nil, updatedAt: nil,
            snoozedUntil: nil, isMuted: muted, pendingApprovalCount: 0, pendingUserInputCount: 0,
            hasActionableProposedPlan: false, hasRunning: state == .working, runningSince: nil,
            hasUnknownTurnState: false, state: state, observedStateSince: now, runtimeStatus: runtime,
            runningSubagentCount: subagents)
    }

    @Test("Only a hold for work or its grace ending in an expired grace is a finished release")
    func finishedRelease() {
        let expired = KeepAwakeDecision.released(.stopGraceExpired, memory: memory)
        let grace = KeepAwakeDecision.holding(.stopGrace(until: now, waiting: false), memory: memory)
        #expect(AfterWorkSleepRule.isFinishedRelease(previous: .holding(.working(count: 1), memory: memory), current: expired))
        #expect(AfterWorkSleepRule.isFinishedRelease(previous: grace, current: expired))
        #expect(!AfterWorkSleepRule.isFinishedRelease(previous: .holding(.timed(until: now), memory: memory), current: expired))
        #expect(!AfterWorkSleepRule.isFinishedRelease(previous: .holding(.manual, memory: memory),
                                                      current: .released(.allIdle, memory: memory)))
        #expect(!AfterWorkSleepRule.isFinishedRelease(previous: .holding(.unknownRetry(until: now), memory: memory), current: expired))
        #expect(!AfterWorkSleepRule.isFinishedRelease(previous: .holding(.working(count: 1), memory: memory),
                                                      current: .released(.batteryCutoff(percent: 5), memory: memory)))
        #expect(!AfterWorkSleepRule.isFinishedRelease(previous: expired, current: expired))
        #expect(!AfterWorkSleepRule.isFinishedRelease(previous: nil, current: expired))
    }

    @Test("Thread blockers, with snoozed waiting or unknown threads still blocking")
    func blockers() {
        let ok = ReadHealth.ok(at: now)
        #expect(AfterWorkSleepRule.threadBlocker(threads: [], health: .stale(lastGood: now, error: "x")) == "T3 read unhealthy")
        #expect(AfterWorkSleepRule.threadBlocker(threads: [thread(.working, runtime: "running")], health: ok) == "agent working")
        #expect(AfterWorkSleepRule.threadBlocker(threads: [thread(.working)], health: ok) == "agents running")
        #expect(AfterWorkSleepRule.threadBlocker(threads: [thread(.idle, subagents: 1)], health: ok) == "agents running")
        #expect(AfterWorkSleepRule.threadBlocker(threads: [thread(.waiting)], health: ok) == "agent waiting")
        #expect(AfterWorkSleepRule.threadBlocker(threads: [thread(.unknown(reason: "x"))], health: ok) == "agent state unknown")
        #expect(AfterWorkSleepRule.threadBlocker(threads: [thread(.waiting, muted: true)], health: ok) == "agent waiting")
        #expect(AfterWorkSleepRule.threadBlocker(threads: [thread(.unknown(reason: "x"), muted: true)], health: ok) == "agent state unknown")
        #expect(AfterWorkSleepRule.threadBlocker(threads: [thread(.idle), thread(.idle, muted: true)], health: ok) == nil)
    }

    @Test("Arms only on an enabled finished release with the user away; reads no sensors while idle")
    func arming() {
        let f = fake()
        tick(f, at: 0, enabled: false, finished: true)
        tick(f, at: 0, finished: true, holding: true)
        tick(f, at: 0)
        #expect(f.controller.afterWork.state == .idle && probeReads(f) == 0)

        let g = fake()
        g.idle = 119
        tick(g, at: 0, finished: true)
        #expect(g.controller.afterWork.state == .idle)
        g.idle = 600
        for offset in 1...3 { tick(g, at: TimeInterval(offset)) }
        #expect(g.controller.afterWork.state == .idle && g.sleeps == 0 && probeReads(g) == 0)
    }

    @Test("Requests once on the tick after arming; later ticks read nothing and never request again")
    func firesOnce() {
        let f = fake()
        arm(f)
        #expect(f.sleeps == 0)
        tick(f, at: 1)
        #expect(f.sleeps == 1 && f.controller.afterWork.state == .done && f.controller.lastFailure == nil)
        let reads = probeReads(f)
        for offset in 2...6 { tick(f, at: TimeInterval(offset)) }
        #expect(f.sleeps == 1 && probeReads(f) == reads)
    }

    @Test("Each wait reason keeps it armed without a request; clearing it fires")
    func waits() {
        let cases: [(String, (FakeReleaseSleep) -> Void, Bool, String?)] = [
            ("lid closed", { $0.lidClosed = true }, true, nil),
            ("lid unreadable", { $0.lidClosed = nil }, true, nil),
            ("readback on", { _ in }, false, nil),
            ("thread blocker", { _ in }, true, "agent waiting"),
            ("screen on", { $0.displaysAsleep = false }, true, nil),
            ("display unreadable", { $0.displaysAsleep = nil }, true, nil),
            ("audio active", { $0.audio = true }, true, nil),
            ("audio unreadable", { $0.audio = nil }, true, nil),
        ]
        for (name, block, readbackOff, blocker) in cases {
            let f = fake()
            arm(f)
            block(f)
            for offset in 1...3 { tick(f, at: TimeInterval(offset), readbackOff: readbackOff, blocker: blocker) }
            #expect(f.sleeps == 0, "\(name)")
            #expect(f.controller.afterWork.state == .armed(since: now), "\(name)")
            f.lidClosed = false
            f.displaysAsleep = true
            f.audio = false
            tick(f, at: 4)
            #expect(f.sleeps == 1, "\(name)")
        }
    }

    @Test("Input after arming: idle equal to the time away still counts as away; one second less cancels")
    func awayBoundary() {
        let still = fake()
        arm(still)
        still.displaysAsleep = false  // keep it waiting so only the away check decides
        still.idle = 60
        tick(still, at: 60)
        #expect(still.controller.afterWork.state == .armed(since: now))
        still.idle = 59
        tick(still, at: 60)
        #expect(still.controller.afterWork.state == .idle && still.sleeps == 0)

        // Idle readings longer than the time away (no input since arming) never cancel.
        let away = fake()
        arm(away)
        away.idle = 120 + 600
        tick(away, at: 600)
        #expect(away.sleeps == 1)
    }

    @Test("Setting off, a hold, confirmed work or input after arming cancel for the release")
    func cancels() {
        for cancel in 0..<4 {
            let f = fake()
            arm(f)
            switch cancel {
            case 0: tick(f, at: 1, enabled: false)
            case 1: tick(f, at: 1, holding: true)
            case 2: tick(f, at: 1, work: true)
            default: f.idle = 30; tick(f, at: 60)
            }
            #expect(f.controller.afterWork.state == .idle && f.sleeps == 0)
            f.idle = 600
            for offset in 61...63 { tick(f, at: TimeInterval(offset)) }
            #expect(f.sleeps == 0)
        }
    }

    @Test("Battery cutoff: work that appears without a hold and then stops never leads to a request")
    func cutoffWork() {
        let f = fake()
        arm(f)
        f.displaysAsleep = false
        tick(f, at: 1)
        tick(f, at: 2, work: true)
        #expect(f.controller.afterWork.state == .idle)
        f.displaysAsleep = true
        f.idle = 900
        for offset in 3...8 { tick(f, at: TimeInterval(offset)) }
        #expect(f.sleeps == 0)
    }

    @Test("Only a fresh T3 read may request; timer ticks read no lid, display or audio")
    func freshReadOnly() {
        let f = fake()
        arm(f)
        for offset in 1...3 { tick(f, at: TimeInterval(offset), fresh: false) }
        #expect(f.sleeps == 0 && probeReads(f) == 0 && f.controller.afterWork.state == .armed(since: now))
        tick(f, at: 4)
        #expect(f.sleeps == 1)
    }

    @Test("Input during the sensor reads cancels just before the request")
    func idleRecheck() {
        let f = fake()
        arm(f)
        f.onAudioRead = { [unowned f] in f.idle = 0 }
        tick(f, at: 5)
        #expect(f.sleeps == 0 && f.controller.afterWork.state == .idle)
    }

    @Test("A wake or DarkWake with no new work makes no second request")
    func wakeKeepsDone() {
        let f = fake()
        arm(f)
        tick(f, at: 1)
        #expect(f.sleeps == 1)
        f.idle = 0
        tick(f, at: 3600, fresh: false)
        f.idle = 600
        for offset in 3601...3605 { tick(f, at: TimeInterval(offset)) }
        #expect(f.sleeps == 1 && f.controller.afterWork.state == .done)
    }

    @Test("One request per release across CL6 and PS1; a hold clears it")
    func oneRequestPerRelease() {
        // CL6 first (lid closed): PS1 goes done and never requests.
        let f = FakeReleaseSleep()
        f.controller.evaluate(releaseCount: 1, enabled: true, protectionOn: true, holding: false,
                              readbackOff: true, agentRowsActive: false, now: now)
        arm(f)
        f.controller.evaluate(releaseCount: 1, enabled: true, protectionOn: true, holding: false,
                              readbackOff: true, agentRowsActive: false, now: now)
        #expect(f.sleeps == 1)
        tick(f, at: 1)
        f.lidClosed = false
        tick(f, at: 2)
        #expect(f.sleeps == 1 && f.controller.afterWork.state == .done)

        // PS1 first: a CL6 request in the same release is skipped.
        let g = fake()
        arm(g)
        tick(g, at: 1)
        #expect(g.sleeps == 1)
        g.lidClosed = true
        for _ in 0..<2 {
            g.controller.evaluate(releaseCount: 1, enabled: true, protectionOn: true, holding: false,
                                  readbackOff: true, agentRowsActive: false, now: now)
        }
        #expect(g.sleeps == 1 && g.controller.rule.state == .done)

        // After a hold both may request again.
        g.lidClosed = false
        tick(g, at: 10, holding: true)
        g.controller.evaluate(releaseCount: 1, enabled: true, protectionOn: true, holding: true,
                              readbackOff: true, agentRowsActive: false, now: now)
        tick(g, at: 20, finished: true)
        tick(g, at: 21)
        #expect(g.sleeps == 2)
    }

    @Test("A refused request shows the shared failure, is not retried and clears on the next hold")
    func refused() {
        let f = fake()
        f.result = -536_870_199
        arm(f)
        tick(f, at: 1)
        #expect(f.controller.lastFailure == -536_870_199)
        for offset in 2...4 { tick(f, at: TimeInterval(offset)) }
        #expect(f.sleeps == 1)
        tick(f, at: 5, holding: true)
        #expect(f.controller.lastFailure == nil)
    }

    @Test("reset() forgets an armed request")
    func resetForgets() {
        let f = fake()
        arm(f)
        f.controller.reset()
        tick(f, at: 1)
        #expect(f.controller.afterWork.state == .idle && f.sleeps == 0)
    }

    @Test("Default operations under tests are inert for PS1")
    func defaultInert() {
        let ops = ReleaseSleepController.Operations.default
        #expect(ops.displaysAsleep() == nil && ops.audioActive() == nil && ops.lidClosed() == nil)
    }
}
