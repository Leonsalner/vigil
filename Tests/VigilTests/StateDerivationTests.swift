import Foundation
import Testing
@testable import Vigil

@Suite("State Derivation & Sorting Tests")
struct StateDerivationTests {
    let baseDate = Date(timeIntervalSince1970: 1700000000) // Fixed point in time

    @Test("Derives waiting state when approval, user input, or proposed plan are present")
    func testWaitingStateDerivation() {
        // Pending approval
        let recordApproval = RawThreadRecord(
            threadId: "t1", title: "Approval Thread", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 1, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: false, runningSinceString: nil, hasUnknownTurnState: false
        )
        #expect(StateDeriver.deriveState(from: recordApproval) == .waiting)

        // Pending user input
        let recordInput = RawThreadRecord(
            threadId: "t2", title: "Input Thread", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 0, pendingUserInputCount: 2, hasActionableProposedPlan: false,
            hasRunning: false, runningSinceString: nil, hasUnknownTurnState: false
        )
        #expect(StateDeriver.deriveState(from: recordInput) == .waiting)

        // Proposed plan
        let recordPlan = RawThreadRecord(
            threadId: "t3", title: "Plan Thread", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: true,
            hasRunning: false, runningSinceString: nil, hasUnknownTurnState: false
        )
        #expect(StateDeriver.deriveState(from: recordPlan) == .waiting)

        // Waiting takes priority over running
        let recordBoth = RawThreadRecord(
            threadId: "t4", title: "Both Thread", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 1, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSinceString: "2023-11-14T22:13:20Z", hasUnknownTurnState: false
        )
        #expect(StateDeriver.deriveState(from: recordBoth) == .waiting)
    }

    @Test("Derives working state when running turn exists without waiting condition")
    func testWorkingStateDerivation() {
        let record = RawThreadRecord(
            threadId: "t-work", title: "Working Thread", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSinceString: "2023-11-14T22:13:20Z", hasUnknownTurnState: false
        )
        #expect(StateDeriver.deriveState(from: record) == .working)
    }

    @Test("Runtime status corroborates but never creates working state")
    func testRuntimeStatusCorroboration() {
        let working = RawThreadRecord(
            threadId: "working", title: "Working", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSinceString: nil, hasUnknownTurnState: false,
            runtimeStatus: "running"
        )
        let summary = StateDeriver.deriveSummary(
            from: working,
            now: baseDate,
            existingSummary: nil,
            hadReadGap: false
        )
        #expect(summary.isConfirmedWorking)
        #expect(!summary.isUncorroboratedWorking)

        let stopped = RawThreadRecord(
            threadId: "stopped", title: "Stopped", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSinceString: nil, hasUnknownTurnState: false,
            runtimeStatus: "stopped"
        )
        let stoppedSummary = StateDeriver.deriveSummary(
            from: stopped,
            now: baseDate,
            existingSummary: nil,
            hadReadGap: false
        )
        #expect(stoppedSummary.isUncorroboratedWorking)

        let idleRuntime = RawThreadRecord(
            threadId: "idle", title: "Idle", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: false, runningSinceString: nil, hasUnknownTurnState: false,
            runtimeStatus: "running"
        )
        let idleSummary = StateDeriver.deriveSummary(
            from: idleRuntime,
            now: baseDate,
            existingSummary: nil,
            hadReadGap: false
        )
        #expect(idleSummary.state == .idle)
        #expect(!idleSummary.isConfirmedWorking)
    }

    @Test("Derives unknown state when unknown turn state is present")
    func testUnknownStateDerivation() {
        let record = RawThreadRecord(
            threadId: "t-unknown", title: "Unknown State Thread", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: false, runningSinceString: nil, hasUnknownTurnState: true
        )
        #expect(StateDeriver.deriveState(from: record) == .unknown(reason: "unrecognised turn state"))

        // Even with running or waiting, unknown raw schema flag is conservative
        let recordConflict = RawThreadRecord(
            threadId: "t-conflict", title: "Conflict Thread", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 1, pendingUserInputCount: 0, hasActionableProposedPlan: true,
            hasRunning: true, runningSinceString: nil, hasUnknownTurnState: true
        )
        #expect(StateDeriver.deriveState(from: recordConflict) == .unknown(reason: "unrecognised turn state"))
    }

    @Test("Derives idle state when no waiting or working conditions exist")
    func testIdleStateDerivation() {
        let record = RawThreadRecord(
            threadId: "t-idle", title: "Idle Thread", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: false, runningSinceString: nil, hasUnknownTurnState: false
        )
        #expect(StateDeriver.deriveState(from: record) == .idle)
    }

    @Test("Muted status derived from future snoozedUntil without mutating state")
    func testMutedDerivation() {
        let future = baseDate.addingTimeInterval(3600)
        let past = baseDate.addingTimeInterval(-3600)

        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]

        let recordMuted = RawThreadRecord(
            threadId: "t-muted", title: "Muted Working", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: f.string(from: future),
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSinceString: nil, hasUnknownTurnState: false
        )
        let summaryMuted = StateDeriver.deriveSummary(
            from: recordMuted,
            now: baseDate,
            existingSummary: nil,
            hadReadGap: false
        )
        #expect(summaryMuted.isMuted == true)
        #expect(summaryMuted.state == .working)

        let recordUnmuted = RawThreadRecord(
            threadId: "t-unmuted", title: "Expired Snooze", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: f.string(from: past),
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSinceString: nil, hasUnknownTurnState: false
        )
        let summaryUnmuted = StateDeriver.deriveSummary(
            from: recordUnmuted,
            now: baseDate,
            existingSummary: nil,
            hadReadGap: false
        )
        #expect(summaryUnmuted.isMuted == false)
        #expect(summaryUnmuted.state == .working)
    }

    @Test("Deterministic sorting orders waiting > working > unknown > idle, then recency, then ID")
    func testSortingRules() {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]

        let d1 = baseDate.addingTimeInterval(100)
        let d2 = baseDate.addingTimeInterval(200)

        func makeSummary(id: String, state: ThreadState, date: Date?) -> ThreadSummary {
            ThreadSummary(
                threadId: id,
                title: "Thread \(id)",
                projectId: nil,
                projectTitle: nil,
                updatedAt: date,
                snoozedUntil: nil,
                isMuted: false,
                pendingApprovalCount: state == .waiting ? 1 : 0,
                pendingUserInputCount: 0,
                hasActionableProposedPlan: false,
                hasRunning: state == .working,
                runningSince: nil,
                hasUnknownTurnState: false,
                state: state,
                observedStateSince: baseDate
            )
        }

        let idleOld = makeSummary(id: "id-idle-old", state: .idle, date: d1)
        let idleNew = makeSummary(id: "id-idle-new", state: .idle, date: d2)
        let idleNoDateA = makeSummary(id: "id-idle-nodate-a", state: .idle, date: nil)
        let idleNoDateB = makeSummary(id: "id-idle-nodate-b", state: .idle, date: nil)
        let workOld = makeSummary(id: "id-work-old", state: .working, date: d1)
        let workNew = makeSummary(id: "id-work-new", state: .working, date: d2)
        let waitOld = makeSummary(id: "id-wait-old", state: .waiting, date: d1)
        let waitNew = makeSummary(id: "id-wait-new", state: .waiting, date: d2)
        let unk = makeSummary(id: "id-unknown", state: .unknown(reason: "bad"), date: d2)

        let input = [idleNoDateB, idleOld, workOld, waitOld, unk, idleNew, idleNoDateA, workNew, waitNew]
        let sorted = StateDeriver.sortSummaries(input)

        let expectedIds = [
            "id-wait-new", "id-wait-old", // waiting (d2 > d1)
            "id-work-new", "id-work-old", // working (d2 > d1)
            "id-unknown",                 // unknown (d2)
            "id-idle-new", "id-idle-old", // idle with dates (d2 > d1)
            "id-idle-nodate-a", "id-idle-nodate-b" // idle without dates (ID tie breaker)
        ]

        #expect(sorted.map(\.threadId) == expectedIds)
    }

    @Test("Aggregate state computation respects priority and health overrides")
    func testAggregateStateComputation() {
        let waitSummary = ThreadSummary(
            threadId: "1", title: "Wait", projectId: nil, projectTitle: nil,
            updatedAt: nil, snoozedUntil: nil, isMuted: false,
            pendingApprovalCount: 1, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: false, runningSince: nil, hasUnknownTurnState: false,
            state: .waiting, observedStateSince: baseDate
        )
        let workSummary = ThreadSummary(
            threadId: "2", title: "Work", projectId: nil, projectTitle: nil,
            updatedAt: nil, snoozedUntil: nil, isMuted: false,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSince: nil, hasUnknownTurnState: false,
            state: .working, observedStateSince: baseDate
        )
        let idleSummary = ThreadSummary(
            threadId: "3", title: "Idle", projectId: nil, projectTitle: nil,
            updatedAt: nil, snoozedUntil: nil, isMuted: false,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: false, runningSince: nil, hasUnknownTurnState: false,
            state: .idle, observedStateSince: baseDate
        )

        let healthy = ReadHealth.ok(at: baseDate)
        let stale = ReadHealth.stale(lastGood: baseDate, error: "Disk read timeout")
        let unavailable = ReadHealth.unavailable(error: "File not found")

        // Healthy priority
        #expect(StateDeriver.computeAggregate(summaries: [waitSummary, workSummary, idleSummary], health: healthy) == .waiting)
        #expect(StateDeriver.computeAggregate(summaries: [workSummary, idleSummary], health: healthy) == .working)
        #expect(StateDeriver.computeAggregate(summaries: [idleSummary], health: healthy) == .idle)
        #expect(StateDeriver.computeAggregate(summaries: [], health: healthy) == .idle)

        // Health failure overrides aggregate to unknown regardless of thread snapshot
        #expect(StateDeriver.computeAggregate(summaries: [waitSummary], health: stale) == .unknown)
        #expect(StateDeriver.computeAggregate(summaries: [workSummary], health: unavailable) == .unknown)
    }

    @Test("Observed state duration resets on state change or read gap, preserves across unchanged polls")
    func testObservedDurationLifecycle() {
        let t0 = baseDate
        let t1 = baseDate.addingTimeInterval(10)
        let t2 = baseDate.addingTimeInterval(20)

        let recordIdle = RawThreadRecord(
            threadId: "t1", title: "T1", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: false, runningSinceString: nil, hasUnknownTurnState: false
        )

        // Initial observation
        let summary1 = StateDeriver.deriveSummary(from: recordIdle, now: t0, existingSummary: nil, hadReadGap: false)
        #expect(summary1.observedStateSince == t0)

        // Unchanged poll at t1 retains t0
        let summary2 = StateDeriver.deriveSummary(from: recordIdle, now: t1, existingSummary: summary1, hadReadGap: false)
        #expect(summary2.observedStateSince == t0)

        // State changes to working at t2 -> resets to t2
        let recordWork = RawThreadRecord(
            threadId: "t1", title: "T1", projectId: nil, projectTitle: nil,
            updatedAtString: nil, snoozedUntilString: nil,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSinceString: nil, hasUnknownTurnState: false
        )
        let summary3 = StateDeriver.deriveSummary(from: recordWork, now: t2, existingSummary: summary2, hadReadGap: false)
        #expect(summary3.observedStateSince == t2)

        // Read gap resets observed duration even if state is identical
        let summary4 = StateDeriver.deriveSummary(from: recordWork, now: t2.addingTimeInterval(30), existingSummary: summary3, hadReadGap: true)
        #expect(summary4.observedStateSince == t2.addingTimeInterval(30))
    }

    @Test("Duration formatting handles working age, observed duration, and missing timestamps")
    func testDurationFormatting() {
        let now = baseDate.addingTimeInterval(3600 + 120 + 5) // 1h 2m 5s

        // Working with timestamp
        let workSummary = ThreadSummary(
            threadId: "w1", title: "Work", projectId: nil, projectTitle: nil,
            updatedAt: nil, snoozedUntil: nil, isMuted: false,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSince: baseDate, hasUnknownTurnState: false,
            state: .working, observedStateSince: baseDate
        )
        #expect(workSummary.formattedDuration(relativeTo: now) == "1h 2m")

        // Working with missing timestamp shows --
        let workNoTimestamp = ThreadSummary(
            threadId: "w2", title: "Work No Time", projectId: nil, projectTitle: nil,
            updatedAt: nil, snoozedUntil: nil, isMuted: false,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSince: nil, hasUnknownTurnState: false,
            state: .working, observedStateSince: baseDate
        )
        #expect(workNoTimestamp.formattedDuration(relativeTo: now) == "--")

        // Idle observed duration
        let idleSummary = ThreadSummary(
            threadId: "i1", title: "Idle", projectId: nil, projectTitle: nil,
            updatedAt: nil, snoozedUntil: nil, isMuted: false,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: false, runningSince: nil, hasUnknownTurnState: false,
            state: .idle, observedStateSince: baseDate.addingTimeInterval(3600) // observed for 2m 5s
        )
        #expect(idleSummary.formattedDuration(relativeTo: now) == "observed 2m")
    }

    @Test("Aggregate glyphs are the approved 1.0d template symbols")
    func testAggregateGlyphs() {
        #expect(AggregateState.waiting.systemSymbolName == "exclamationmark.circle.fill")
        #expect(AggregateState.working.systemSymbolName == "bolt.fill")
        #expect(AggregateState.unknown.systemSymbolName == "questionmark.circle")
        #expect(AggregateState.idle.systemSymbolName == "flame")
        // Thread-row glyphs are unchanged.
        #expect(ThreadState.idle.badgeSymbolName == "circle")
        #expect(ThreadState.unknown(reason: "x").badgeSymbolName == "questionmark.circle.fill")
    }
}
