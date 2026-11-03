import Foundation
import Testing
@testable import Vigil

@Suite("Thread groups (B50)")
struct ThreadGroupsTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func thread(
        _ id: String,
        _ state: ThreadState = .idle,
        parent: String? = nil,
        runtime: String? = "running",
        approvals: Int? = nil,
        input: Int = 0,
        runningAgents: Int = 0,
        agentRunning: Bool = false,
        updated: TimeInterval = 0,
        running: TimeInterval? = nil,
        muted: Bool = false
    ) -> ThreadSummary {
        ThreadSummary(
            threadId: id, title: id, projectId: "p", projectTitle: "p",
            updatedAt: t0.addingTimeInterval(updated), snoozedUntil: nil, isMuted: muted,
            pendingApprovalCount: approvals ?? (state == .waiting && input == 0 ? 1 : 0),
            pendingUserInputCount: input, hasActionableProposedPlan: false,
            hasRunning: state == .working, runningSince: running.map { t0.addingTimeInterval($0) },
            hasUnknownTurnState: false, state: state, observedStateSince: t0.addingTimeInterval(updated),
            runtimeStatus: state == .working ? runtime : nil, parentThreadId: parent,
            runningSubagentCount: runningAgents, subagentRunning: agentRunning
        )
    }

    @Test("Agents nest under their parent; orphans stay top-level")
    func groupingAndOrphans() throws {
        let groups = ThreadGroups.make([
            thread("parent"), thread("a", .working, parent: "parent"), thread("b", parent: "parent"),
            thread("orphan", .working, parent: "archived"),
        ])
        #expect(Set(groups.map(\.id)) == ["parent", "orphan"])
        let parent = try #require(groups.first { $0.id == "parent" })
        #expect(parent.agentCount == 1 && parent.shownAgentCount == 0) // "Waiting on 1 agent" says it
        #expect(parent.children.map(\.id) == ["a", "b"])
        #expect(parent.children[1].rollup == .idle)
        #expect(groups.first { $0.id == "orphan" }?.rollup == .working)
    }

    @Test("Agents of agents fold into their depth-1 row")
    func depthTwoRollup() throws {
        let groups = ThreadGroups.make([
            thread("root"), thread("workflow", parent: "root"),
            thread("g1", .working, parent: "workflow", running: -120), thread("g2", parent: "workflow"),
        ])
        #expect(groups.map(\.id) == ["root"])
        let root = try #require(groups.first)
        #expect(root.agentCount == 1)
        #expect(root.rollup == .waitingOnAgents(count: 1, confirmed: true, since: t0.addingTimeInterval(-120)))
        let workflow = try #require(root.children.first)
        #expect(workflow.children.isEmpty)
        #expect(workflow.agentCount == 1 && workflow.shownAgentCount == 0)
        #expect(workflow.rollup == .waitingOnAgents(count: 1, confirmed: true, since: t0.addingTimeInterval(-120)))
    }

    @Test("The trailing agent count shows only agents still working")
    func workingAgentCount() throws {
        let done = (1...15).map { thread("done\($0)", parent: "p") }
        let working = ThreadGroups.make([thread("p", .working), thread("a", .working, parent: "p")] + done)
        let parent = try #require(working.first)
        #expect(parent.children.count == 16)
        #expect(parent.agentCount == 1 && parent.shownAgentCount == 1)
        let finished = try #require(ThreadGroups.make([thread("p", .working)] + done).first)
        #expect(finished.children.count == 15 && finished.shownAgentCount == 0)
    }

    @Test("A parent cycle still lists every thread once")
    func cycle() {
        let groups = ThreadGroups.make([thread("a", parent: "b"), thread("b", .working, parent: "a"), thread("self", parent: "self")])
        let listed = groups.flatMap { [$0.id] + $0.children.map(\.id) }
        #expect(listed.sorted() == ["a", "b", "self"])
    }

    @Test("Rollup states, labels and priority")
    func rollupStates() throws {
        let two = ThreadGroups.make([
            thread("p"), thread("a", .working, parent: "p", runtime: nil), thread("b", .unknown(reason: "x"), parent: "p"),
        ])
        #expect(two.first?.rollup == .waitingOnAgents(count: 2, confirmed: false, since: nil))
        let p = try #require(two.first)
        #expect(ThreadRowText(p).secondary == "p · Waiting on 2 agents")
        #expect(ThreadRowText(p).symbol == "hourglass")

        // Running agent rows count even without listed agent threads; an agent with no turns runs by its row.
        let native = ThreadGroups.make([thread("p", runningAgents: 1), thread("w", parent: "p", agentRunning: true)])
        #expect(native.first?.rollup == .waitingOnAgents(count: 1, confirmed: false, since: nil))
        #expect(ThreadRowText(try #require(native.first)).secondary == "p · Waiting on 1 agent")
        #expect(native.first?.children.first?.rollup == .working)
        let agentRow = try #require(native.first?.children.first)
        #expect(ThreadRowText(agentRow, isChild: true).secondary == "p · Working unconfirmed: agent row only")

        #expect(ThreadGroups.make([thread("p", .working), thread("a", .working, parent: "p")]).first?.rollup == .working)
        #expect(ThreadGroups.make([thread("p", .unknown(reason: "x")), thread("a", parent: "p")]).first?.rollup == .unknown(reason: "x"))
        let done = ThreadGroups.make([thread("p"), thread("a", parent: "p")])
        #expect(done.first?.rollup == .idle)
        #expect(ThreadGroups.attention([thread("p"), thread("a", parent: "p")]).isEmpty)
        let child = try #require(done.first?.children.first)
        #expect(ThreadRowText(child, isChild: true).secondary == "p · Done")
    }

    @Test("An agent's request surfaces on its parent with the reason")
    func needsYouBubbles() throws {
        let approval = ThreadGroups.make([thread("p"), thread("a", .waiting, parent: "p", updated: 5), thread("b", .working, parent: "p")])
        #expect(approval.first?.rollup == .needsYou(reason: "Agent needs approval", since: t0.addingTimeInterval(5)))
        #expect(ThreadRowText(try #require(approval.first)).secondary == "p · Agent needs approval")
        let reply = ThreadGroups.make([thread("p", .working), thread("w"), thread("a", .waiting, parent: "w", input: 1), thread("w2", parent: "p")])
        #expect(reply.first { $0.id == "w" }?.rollup == .needsYou(reason: "Agent needs your reply", since: t0))
        let own = ThreadGroups.make([thread("p", .waiting, approvals: 2), thread("a", .waiting, parent: "p")])
        #expect(ThreadRowText(try #require(own.first)).secondary == "p · 2 approvals")
        #expect(AttentionCounts(own.flatMap { [$0.thread] + $0.children.map(\.thread) }) == AttentionCounts(working: 0, waiting: 1, unknown: 0))
    }

    @Test("A snoozed parent mutes its group; a snoozed agent mutes itself, as in the icon")
    func mute() {
        #expect(ThreadGroups.attention([thread("p", muted: true), thread("a", .waiting, parent: "p")]).isEmpty)
        #expect(ThreadGroups.attention([thread("p"), thread("a", .working, parent: "p", muted: true)]).isEmpty)
    }

    @Test("Groups order by rollup, then the latest update anywhere in the group")
    func ordering() {
        let groups = ThreadGroups.make([
            thread("quiet", updated: 100), thread("busy", .working, updated: 1),
            thread("parent", updated: 2), thread("agent", .working, parent: "parent", updated: 50),
            thread("asks", .waiting, updated: 0), thread("zz", .working, updated: 1),
        ])
        #expect(groups.map(\.id) == ["asks", "parent", "busy", "zz", "quiet"])
    }

    @Test("The headline counts top-level groups")
    func headlineCounts() {
        let threads = [
            thread("p"), thread("a", .working, parent: "p"), thread("b", .working, parent: "p"), thread("c", .working, parent: "p"),
        ]
        #expect(AttentionCounts(threads) == AttentionCounts(working: 1, waiting: 0, unknown: 0))
        let headline = PanelHeadline.make(threads: threads, health: .ok(at: t0), readProblem: nil, hasUsageSource: true, now: t0)
        #expect(headline.title == "1 agent working")
        let asks = threads + [thread("d", .waiting, parent: "p")]
        #expect(PanelHeadline.make(threads: asks, health: .ok(at: t0), readProblem: nil, hasUsageSource: true, now: t0).title == "1 agent needs you")
    }
}
