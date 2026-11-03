import Foundation
import Testing
@testable import Vigil

@Suite("Attention overview and unrecognised-state keep-awake")
struct AttentionTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let settings = KeepAwakeSettings(afterAgentsStop: 60, unknownRetry: 120, batteryThreshold: 20)

    private func thread(
        _ id: String,
        state: ThreadState,
        muted: Bool = false,
        runtimeStatus: String? = nil
    ) -> ThreadSummary {
        ThreadSummary(
            threadId: id,
            title: id,
            projectId: nil,
            projectTitle: nil,
            updatedAt: nil,
            snoozedUntil: muted ? t0.addingTimeInterval(3_600) : nil,
            isMuted: muted,
            pendingApprovalCount: state == .waiting ? 1 : 0,
            pendingUserInputCount: 0,
            hasActionableProposedPlan: false,
            hasRunning: state == .working,
            runningSince: nil,
            hasUnknownTurnState: false,
            state: state,
            observedStateSince: t0,
            runtimeStatus: runtimeStatus
        )
    }

    private func evaluate(_ threads: [ThreadSummary], health: ReadHealth? = nil, now: Date? = nil, memory: KeepAwakeMemory = KeepAwakeMemory()) -> KeepAwakeDecision {
        KeepAwakePolicy.evaluate(KeepAwakeInputs(
            threads: threads,
            health: health ?? .ok(at: t0),
            battery: nil,
            hold: .automatic,
            settings: settings,
            now: now ?? t0,
            memory: memory
        ))
    }

    @Test("Overview lists only working, waiting and unknown threads and hides snoozed ones")
    func overviewFilter() {
        let threads = [
            thread("work", state: .working, runtimeStatus: "running"),
            thread("wait", state: .waiting),
            thread("odd", state: .unknown(reason: "fixture")),
            thread("idle", state: .idle),
            thread("snoozedWait", state: .waiting, muted: true),
            thread("snoozedWork", state: .working, muted: true, runtimeStatus: "running")
        ]
        #expect(StateDeriver.attentionThreads(threads).map(\.threadId) == ["work", "wait", "odd"])
        let counts = AttentionCounts(threads)
        #expect(counts == AttentionCounts(working: 1, waiting: 1, unknown: 1))
        #expect(counts.headerText == "1 working · 1 waiting · 1 unknown")
    }

    @Test("Header omits zero parts and is empty when nothing needs attention")
    func headerText() {
        #expect(AttentionCounts(working: 2, waiting: 0, unknown: 0).headerText == "2 working")
        #expect(AttentionCounts(working: 0, waiting: 3, unknown: 1).headerText == "3 waiting · 1 unknown")
        #expect(AttentionCounts(working: 0, waiting: 0, unknown: 0).headerText == nil)
        #expect(AttentionCounts([thread("idle", state: .idle), thread("s", state: .waiting, muted: true)]).headerText == nil)
    }

    @Test("Aggregate icon ignores snoozed threads")
    func aggregateIgnoresSnoozed() {
        let health = ReadHealth.ok(at: t0)
        #expect(StateDeriver.computeAggregate(summaries: [thread("s", state: .waiting, muted: true), thread("i", state: .idle)], health: health) == .idle)
        #expect(StateDeriver.computeAggregate(summaries: [thread("s", state: .unknown(reason: "x"), muted: true)], health: health) == .idle)
        #expect(StateDeriver.computeAggregate(summaries: [thread("w", state: .working)], health: health) == .working)
    }

    @Test("Snoozed waiting or unknown threads do not hold, but snoozed confirmed work still does")
    func snoozedKeepAwake() {
        #expect(evaluate([thread("s", state: .waiting, muted: true), thread("i", state: .idle)]).release == .allIdle)
        #expect(evaluate([thread("s", state: .unknown(reason: "x"), muted: true), thread("i", state: .idle)]).release == .allIdle)
        #expect(evaluate([thread("s", state: .working, muted: true, runtimeStatus: "running")]).reason == .working(count: 1))
    }

    @Test("Keep-awake lines say agents, not threads")
    func keepAwakeLinesSayAgents() {
        let one = evaluate([thread("w", state: .working, runtimeStatus: "running")])
        #expect(one.displayLine(now: t0, settings: settings) == "Keeping the Mac awake — 1 agent working")
        let two = evaluate([thread("a", state: .working, runtimeStatus: "running"), thread("b", state: .working, runtimeStatus: "running")])
        #expect(two.displayLine(now: t0, settings: settings) == "Keeping the Mac awake — 2 agents working")
    }

    @Test("An unrecognised thread on a healthy read is not described as tracking lost")
    func unrecognisedWording() {
        let odd = [thread("odd", state: .unknown(reason: "unrecognised turn state: pending"))]
        let first = evaluate(odd)
        #expect(first.reason == .unrecognisedState(count: 1, until: t0.addingTimeInterval(120)))
        #expect(first.displayLine(now: t0, settings: settings) == "Keeping the Mac awake — 1 agent in an unrecognised state; releasing in 2m 0s")
        #expect(first.assertionName == "Vigil — unrecognised thread state")

        let expired = evaluate(odd, now: t0.addingTimeInterval(121), memory: first.memory)
        #expect(expired.release == .unrecognisedExpired(count: 1))
        #expect(expired.displayLine(now: t0.addingTimeInterval(121), settings: settings) == "Not holding — 1 agent unrecognised for more than 2m")

        let lost = evaluate(odd, health: .stale(lastGood: t0, error: "injected"))
        #expect(lost.reason == .unknownRetry(until: t0.addingTimeInterval(120)))
        #expect(lost.displayLine(now: t0, settings: settings).contains("tracking lost"))
    }
}
