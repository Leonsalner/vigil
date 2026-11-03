import Foundation
import IOKit.pwr_mgt
import SQLite3
import Testing
@testable import Vigil

// B52 bug hunt: keep-awake policy, power, closed lid as the app uses it, and T3 thread tracking.
// The bugs found here are fixed (B52 fix pass) and asserted directly; the rest pin behaviour worth keeping.
// Everything here is inert: fake pmset runners, fake sleep operations, temporary SQLite files.

private let base = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

private func summary(
    _ id: String, _ state: ThreadState, runtime: String? = nil, muted: Bool = false, parent: String? = nil,
    runningSince: Date? = nil, runningAgents: Int = 0, agentRowRunning: Bool = false
) -> ThreadSummary {
    ThreadSummary(
        threadId: id, title: id, projectId: nil, projectTitle: nil, updatedAt: nil, snoozedUntil: nil,
        isMuted: muted, pendingApprovalCount: state == .waiting ? 1 : 0, pendingUserInputCount: 0,
        hasActionableProposedPlan: false, hasRunning: state == .working, runningSince: runningSince,
        hasUnknownTurnState: false, state: state, observedStateSince: base, runtimeStatus: runtime,
        parentThreadId: parent, runningSubagentCount: runningAgents, subagentRunning: agentRowRunning)
}

private let settings = KeepAwakeSettings(afterAgentsStop: 60, unknownRetry: 120, batteryThreshold: 20)

private func evaluate(
    _ threads: [ThreadSummary], now: Date, memory: KeepAwakeMemory = KeepAwakeMemory(),
    health: ReadHealth = .ok(at: base), battery: BatteryReading? = nil, hold: KeepAwakeHold = .automatic
) -> KeepAwakeDecision {
    KeepAwakePolicy.evaluate(KeepAwakeInputs(
        threads: threads, health: health, battery: battery, hold: hold, settings: settings, now: now, memory: memory))
}

private func pmset(_ value: String) -> Data { Data("System-wide power settings:\n SleepDisabled \(value)\n".utf8) }

// MARK: - Keep-awake policy

@Suite("Bug hunt: keep-awake policy edges")
struct BugHuntKeepAwakePolicyTests {
    @Test("A wall-clock step backwards never stretches the stop grace past its setting")
    func clockBackwardStretchesGrace() {
        let work = evaluate([summary("a", .working, runtime: "running")], now: at(-10))
        let stop = evaluate([summary("a", .idle)], now: at(0), memory: work.memory)
        #expect(stop.reason == .stopGrace(until: at(60), waiting: false))
        // The user (or NTP) sets the clock back one hour; nothing else changes.
        let jumped = evaluate([summary("a", .idle)], now: at(-3_600), memory: stop.memory)
        guard case .stopGrace(let until, _)? = jumped.reason else {
            Issue.record("expected the grace to still hold, got \(String(describing: jumped.reason))")
            return
        }
        #expect(until.timeIntervalSince(at(-3_600)) <= settings.afterAgentsStop)
        let late = evaluate([summary("a", .idle)], now: at(-3_600 + 61), memory: jumped.memory)
        #expect(late.release == .stopGraceExpired)
    }

    @Test("Confirmed work holds with no upper bound (BG1), but over 6 h the awake line says to check T3")
    func staleConfirmedWorkHoldsIndefinitely() {
        // A T3 crash can leave a running turn, an active provider thread and a ready session behind.
        let stale = summary("a", .working, runtime: "running", runningSince: at(-3 * 86_400))
        var memory = KeepAwakeMemory()
        for hour in 0..<48 {
            let now = at(TimeInterval(hour) * 3_600)
            let decision = evaluate([stale], now: now, memory: memory)
            #expect(decision.reason == .working(count: 1))
            #expect(KeepAwakePolicy.hasStaleWork(threads: [stale], now: now))
            memory = decision.memory
        }
        let fresh = summary("b", .working, runtime: "running", runningSince: at(-6 * 3_600 + 1))
        #expect(!KeepAwakePolicy.hasStaleWork(threads: [fresh], now: at(0)))
        #expect(KeepAwakePolicy.hasStaleWork(threads: [fresh], now: at(2)))
        // Only confirmed work: an uncorroborated row or a waiting thread never gets the note.
        #expect(!KeepAwakePolicy.hasStaleWork(threads: [summary("c", .working, runningSince: at(-86_400))], now: at(0)))
        let decision = evaluate([stale], now: at(0))
        #expect(AwakeLine.text(decision: decision, failed: false, now: at(0), staleWork: true)
                == "Keeping Mac awake · working for over 6 h — check T3")
        #expect(AwakeLine.text(decision: decision, failed: false, now: at(0)) == "Keeping Mac awake")
    }

    @Test("Background-only work (no running turn) gets the 6 h note from its first-seen time")
    func staleBackgroundOnlyWork() {
        func background(since: Date) -> ThreadSummary {
            ThreadSummary(
                threadId: "bg", title: "bg", projectId: nil, projectTitle: nil, updatedAt: nil, snoozedUntil: nil,
                isMuted: false, pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
                hasRunning: false, runningSince: nil, hasUnknownTurnState: false, state: .working,
                observedStateSince: base, runtimeStatus: "ready", backgroundWorkCount: 1,
                backgroundFirstSeen: ["t1": since])
        }
        let thread = background(since: at(-6 * 3_600 + 1))
        #expect(thread.isConfirmedWorking)
        #expect(!KeepAwakePolicy.hasStaleWork(threads: [thread], now: at(0)))
        #expect(KeepAwakePolicy.hasStaleWork(threads: [thread], now: at(2)))
        // Still holds; only the note is added.
        #expect(evaluate([thread], now: at(2)).reason == .working(count: 1))
    }

    @Test("Battery cutoff during work: the stop still runs its grace clock, and charging resumes only what is left")
    func cutoffDuringWorkThenCharge() {
        let low = BatteryReading(percent: 5, isOnBatteryPower: true)
        let charging = BatteryReading(percent: 5, isOnBatteryPower: false)
        let work = evaluate([summary("a", .working, runtime: "running")], now: at(-10), battery: low)
        #expect(work.release == .batteryCutoff(percent: 5) && work.memory.workPending)
        let charged = evaluate([summary("a", .working, runtime: "running")], now: at(-5), memory: work.memory, battery: charging)
        #expect(charged.reason == .working(count: 1))
        let stopCut = evaluate([summary("a", .idle)], now: at(0), memory: charged.memory, battery: low)
        #expect(stopCut.release == .batteryCutoff(percent: 5) && stopCut.memory.stoppedAt == at(0))
        let resumed = evaluate([summary("a", .idle)], now: at(30), memory: stopCut.memory, battery: charging)
        #expect(resumed.reason == .stopGrace(until: at(60), waiting: false))
        let late = evaluate([summary("a", .idle)], now: at(61), memory: resumed.memory, battery: charging)
        #expect(late.release == .stopGraceExpired)
        #expect(AfterWorkSleepRule.isFinishedRelease(previous: resumed, current: late))
        // A grace that ends under the cutoff is never a finished release for PS1, even once charging.
        let endedCut = evaluate([summary("a", .idle)], now: at(61), memory: stopCut.memory, battery: low)
        #expect(endedCut.release == .batteryCutoff(percent: 5) && endedCut.memory.stopClosed)
        let afterCharge = evaluate([summary("a", .idle)], now: at(62), memory: endedCut.memory, battery: charging)
        #expect(afterCharge.release == .stopGraceExpired)
        #expect(!AfterWorkSleepRule.isFinishedRelease(previous: endedCut, current: afterCharge))
    }

    @Test("A running agent row on a thread whose parent is not listed postpones the stop and blocks PS1")
    func orphanAgentRowDoesNotPostpone() {
        // The panel shows this agent as working (its own agent row is running, no turns of its own).
        let orphan = summary("gone:child", .idle, parent: "gone", agentRowRunning: true)
        #expect(ThreadGroups.make([orphan]).first?.rollup == .working)

        let work = evaluate([summary("gone:child", .working, runtime: "running", parent: "gone", agentRowRunning: true)], now: at(-10))
        let next = evaluate([orphan], now: at(0), memory: work.memory)
        #expect(next.memory.stoppedAt == nil && next.memory.workPending)
        #expect(AfterWorkSleepRule.threadBlocker(threads: [orphan], health: .ok(at: base)) == "agents running")
        // When the agent row stops, the stop starts.
        let done = evaluate([summary("gone:child", .idle, parent: "gone")], now: at(5), memory: next.memory)
        #expect(done.memory.stoppedAt == at(5))
        // With the parent listed, the parent's count postpones the stop as SPEC B50 says.
        let listed = evaluate([summary("p", .idle, runningAgents: 1), summary("p:child", .idle, parent: "p", agentRowRunning: true)],
                              now: at(0), memory: work.memory)
        #expect(listed.memory.stoppedAt == nil && listed.memory.workPending)
    }

    @Test("A snoozed parent hides its group, its waiting agent's glyph and the grace's 'waiting on you'")
    func snoozedParentWaitingChild() {
        let parent = summary("p", .idle, muted: true)
        let child = summary("p:child", .waiting, parent: "p")
        #expect(ThreadGroups.attention([parent, child]).isEmpty)
        #expect(AttentionCounts([parent, child]).headerText == nil)
        #expect(StateDeriver.computeAggregate(summaries: [parent, child], health: .ok(at: base)) == .idle)
        // Deeper agents follow the snoozed ancestor too; an unsnoozed parent shows its waiting agent.
        let grandchild = summary("p:child:g", .waiting, parent: "p:child")
        #expect(StateDeriver.openThreads([parent, child, grandchild]).isEmpty)
        #expect(StateDeriver.computeAggregate(summaries: [summary("p", .idle), child], health: .ok(at: base)) == .waiting)
        // A snoozed agent under an unsnoozed parent counts nowhere: not in the header, the row or the icon.
        let snoozedAgent = summary("p:agent", .working, runtime: "running", muted: true, parent: "p", agentRowRunning: true)
        let openParent = summary("p", .idle, runningAgents: 1)
        #expect(ThreadGroups.attention([openParent, snoozedAgent]).isEmpty)
        #expect(AttentionCounts([openParent, snoozedAgent]).headerText == nil)
        #expect(StateDeriver.computeAggregate(summaries: [openParent, snoozedAgent], health: .ok(at: base)) == .idle)
        let other = summary("p:other", .working, runtime: "running", parent: "p", agentRowRunning: true)
        let both = ThreadGroups.attention([summary("p", .idle, runningAgents: 2), snoozedAgent, other])
        #expect(both.count == 1 && both[0].children.map(\.thread.threadId) == ["p:other"])
        #expect(both[0].rollup == .waitingOnAgents(count: 1, confirmed: true, since: nil))
        #expect(AttentionCounts([openParent, snoozedAgent]).working == 0)
        let work = evaluate([summary("p", .idle, muted: true), summary("p:child", .working, runtime: "running", parent: "p")], now: at(-10))
        let stop = evaluate([parent, child], now: at(0), memory: work.memory)
        #expect(stop.reason == .stopGrace(until: at(60), waiting: false))
        // PS1 stays snooze-blind (the safe side): the waiting agent still blocks.
        #expect(AfterWorkSleepRule.threadBlocker(threads: [parent, child], health: .ok(at: base)) == "agent waiting")
    }
}

// MARK: - PS1 and CL6

@MainActor
@Suite("Bug hunt: release and after-work sleep")
struct BugHuntReleaseSleepTests {
    @Test("PS1: a wall-clock step backwards after arming still detects input after arming")
    func ps1ClockBackward() {
        let f = FakeReleaseSleep()
        f.lidClosed = false
        func tick(_ offset: TimeInterval, uptime: TimeInterval, finished: Bool = false) {
            f.uptime = uptime
            f.controller.evaluateAfterWork(enabled: true, finishedRelease: finished, holding: false, confirmedWork: false,
                                           freshRead: true, readbackOff: true, threadBlocker: nil, now: at(offset))
        }
        tick(0, uptime: 0, finished: true)
        #expect(f.controller.afterWork.state == .armed(since: at(0)))
        // 25 real minutes later the user has typed and left again (idle 11 min), but the clock was set back 30 min.
        // Time away is measured on the monotonic clock (25 min), not the wall clock (-5 min).
        f.idle = 660
        tick(-300, uptime: 1_500)
        #expect(f.sleeps == 0 && f.controller.afterWork.state == .idle)
    }

    @Test("CL6: a release whose assertion release fails once still arms once the assertion is gone")
    func cl6EdgeLostWhileAssertionLingers() {
        var sleepDisabled = "0"
        let closedLid = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" { sleepDisabled = arguments.last!; return (0, Data()) }
            return (0, pmset(sleepDisabled))
        })
        var releaseFailures = 1
        let assertion = PowerAssertionController(operations: .init(
            create: { _ in (0, 9) }, rename: { _, _ in 0 },
            release: { _ in
                if releaseFailures > 0 { releaseFailures -= 1; return kIOReturnError }
                return kIOReturnSuccess
            }))
        let f = FakeReleaseSleep()
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-bughunt"), powerAssertion: assertion,
                                batteryMonitor: BatteryMonitor(reader: { nil }), closedLid: closedLid, releaseSleep: f.controller)
        closedLid.enabled = true
        store.start()
        defer { store.stop() }
        store.hold = .untilDismissed
        store.hold = .automatic
        let later = Date().addingTimeInterval(3_600)
        store.evaluateKeepAwake(now: later)
        #expect(closedLid.releaseCount == 1 && assertion.assertionID != nil)
        store.evaluateKeepAwake(now: later.addingTimeInterval(1))
        #expect(assertion.assertionID == nil)
        for second in 2...5 { store.evaluateKeepAwake(now: later.addingTimeInterval(TimeInterval(second))) }
        #expect(f.sleeps == 1)
    }
}

// MARK: - Closed lid controller

@MainActor
@Suite("Bug hunt: closed-lid controller with the feature off")
struct BugHuntClosedLidTests {
    @Test("Feature off and no sudoers rule: launch and hold changes run no sudo and show nothing")
    func featureOffNoRuleShowsSetupNeeded() {
        var sudoCalls = 0
        let controller = ClosedLidController(run: { executable, _ in
            if executable == "/usr/bin/sudo" { sudoCalls += 1; return (1, Data()) }
            return (0, pmset("0"))
        })
        #expect(!controller.enabled)
        #expect(controller.state == .off && sudoCalls == 0)
        controller.tick()
        #expect(controller.state == .off)
        controller.update(wantsHold: true)
        controller.update(wantsHold: false)
        #expect(controller.state == .off && controller.state.displayLine == nil)
        #expect(sudoCalls == 0 && controller.releaseCount == 0)
    }

    @Test("Feature off: launch, disable and quit still clear a leftover 1, and a failed sudo stays .off")
    func featureOffClearsLeftoverOnLaunch() {
        var sleepDisabled = "1"  // e.g. left by a crash while protecting.
        var sudoFails = true
        var writes: [String] = []
        let controller = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" {
                writes.append(arguments.last!)
                if sudoFails { return (1, Data()) }
                sleepDisabled = arguments.last!
                return (0, Data())
            }
            return (0, pmset(sleepDisabled))
        })
        #expect(writes == ["0"] && controller.state == .off && !controller.state.needsAttention)
        sudoFails = false
        controller.releaseBlocking()
        #expect(writes == ["0", "0"] && sleepDisabled == "0" && controller.state == .off)
        controller.releaseBlocking()
        #expect(writes.count == 2)
    }

    @Test("Feature off: a tick leaves SleepDisabled 1 set by the user or another app alone")
    func featureOffTickClearsExternalSetting() {
        var sleepDisabled = "0"
        var writes: [String] = []
        let controller = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" { sleepDisabled = arguments.last!; writes.append(arguments.last!); return (0, Data()) }
            return (0, pmset(sleepDisabled))
        })
        writes.removeAll()
        sleepDisabled = "1"  // e.g. `sudo pmset -a disablesleep 1` or another closed-lid app.
        controller.tick()
        #expect(writes.isEmpty && sleepDisabled == "1")
        #expect(controller.state == .off && controller.state.displayLine == nil)
    }

    @Test("Readback disagreeing after a release never arms CL6, even when a later tick fixes it")
    func stuckReadbackThenFixed() {
        var sleepDisabled = "0"
        var stuck = false
        let controller = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" { if !stuck { sleepDisabled = arguments.last! }; return (0, Data()) }
            return (0, pmset(sleepDisabled))
        })
        controller.enabled = true
        controller.update(wantsHold: true)
        stuck = true
        controller.update(wantsHold: false)
        #expect(controller.state == .unavailable("sleep is still disabled") && controller.releaseCount == 0)
        stuck = false
        controller.tick()
        #expect(controller.state == .inactive && controller.releaseCount == 0)
    }

    @Test("sudo that cannot launch, or an unparseable readback, never claims protection")
    func sudoThrowsAndGarbledReadback() {
        struct Missing: Error {}
        var garbled = false
        let controller = ClosedLidController(run: { executable, _ in
            if executable == "/usr/bin/sudo" { throw Missing() }
            return (0, garbled ? Data("System-wide power settings:\n SleepDisabled 1\n SleepDisabled 0\n".utf8) : pmset("1"))
        })
        controller.enabled = true
        controller.update(wantsHold: true)
        #expect(controller.state == .setupNeeded)
        garbled = true
        controller.tick()
        #expect(controller.state != .active)
    }
}

// MARK: - T3 database

private final class BugHuntV2 {
    let directory: URL
    let path: String
    private(set) var writer: OpaquePointer?

    init(journal: String = "WAL") throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-bughunt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent("statev2.sqlite").path
        try open(journal: journal)
    }

    func open(journal: String = "WAL") throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw T3DatabaseError.openFailed(code: -1, message: "fixture") }
        writer = db
        try execute("PRAGMA journal_mode = \(journal);")
        try execute(Self.schema)
    }

    func closeWriter() {
        sqlite3_close(writer)
        writer = nil
    }

    deinit {
        closeWriter()
        try? FileManager.default.removeItem(at: directory)
    }

    func execute(_ sql: String) throws {
        let code = sqlite3_exec(writer, sql, nil, nil, nil)
        guard code == SQLITE_OK else {
            throw T3DatabaseError.stepFailed(code: code, message: String(cString: sqlite3_errmsg(writer)))
        }
    }

    func seedWorking(thread: String = "t") throws {
        try execute("""
        INSERT INTO orchestration_v2_projection_threads (thread_id, title) VALUES ('\(thread)', 'T');
        INSERT INTO orchestration_v2_projection_provider_sessions VALUES ('s-\(thread)', '\(thread)', 'ready');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('pt-\(thread)', '\(thread)', 's-\(thread)', 'active');
        INSERT INTO orchestration_v2_projection_provider_turns VALUES ('turn-\(thread)', '\(thread)', 'pt-\(thread)', 1, 'running', '2026-10-28T08:00:00Z', NULL);
        """)
    }

    static let schema = """
    CREATE TABLE IF NOT EXISTS projection_projects (project_id TEXT PRIMARY KEY, title TEXT);
    CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (
      thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT NOT NULL,
      updated_at TEXT DEFAULT '2026-10-28T08:00:00Z', archived_at TEXT, deleted_at TEXT,
      active_provider_thread_id TEXT, payload_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_sessions (provider_session_id TEXT PRIMARY KEY, thread_id TEXT, status TEXT);
    CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_threads (
      provider_thread_id TEXT PRIMARY KEY, thread_id TEXT, provider_session_id TEXT, status TEXT);
    CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_turns (
      provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL,
      ordinal INTEGER NOT NULL, status TEXT, started_at TEXT, completed_at TEXT);
    CREATE TABLE IF NOT EXISTS orchestration_v2_projection_runtime_requests (
      runtime_request_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, kind TEXT, status TEXT, resolved_at TEXT);
    CREATE TABLE IF NOT EXISTS orchestration_v2_projection_plans (plan_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, kind TEXT, status TEXT);
    CREATE TABLE IF NOT EXISTS orchestration_v2_projection_subagents (
      subagent_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, child_thread_id TEXT, status TEXT NOT NULL);
    """
}

@Suite("Bug hunt: T3 database reads")
struct BugHuntT3DatabaseTests {
    /// Renames a fresh, empty statev2 file over the fixture's path, as a T3 rebuild or restore would.
    private func replace(_ fixture: BugHuntV2) {
        fixture.closeWriter()
        let fresh = fixture.directory.appendingPathComponent("rebuilt.sqlite").path
        var db: OpaquePointer?
        #expect(sqlite3_open(fresh, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "PRAGMA journal_mode = DELETE;" + BugHuntV2.schema, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: fixture.path + suffix) }
        #expect(rename(fresh, fixture.path) == 0)
    }

    @Test("A statev2 file replaced at the same path recovers within a few polls (at most one stale read)",
          arguments: ["DELETE", "WAL"])
    func replacedFileRecovers(journal: String) throws {
        let fixture = try BugHuntV2(journal: journal)
        try fixture.seedWorking()
        let reader = T3Database(userdataDirectory: fixture.directory.path)
        defer { reader.close() }
        #expect(try reader.fetchThreads().count == 1)
        replace(fixture)
        // SQLite notices the moved file (SQLITE_IOERR) within a read or two; fetchThreads then closes and
        // reopens. With a rollback journal one poll may still return the old rows as healthy.
        var outcomes: [String] = []
        for _ in 0..<3 {
            do {
                let rows = try reader.fetchThreads()
                outcomes.append(rows.isEmpty ? "new" : "stale")
                if rows.isEmpty { break }
            } catch {
                outcomes.append("error")
            }
        }
        #expect(outcomes.last == "new", "\(journal): \(outcomes)")
        #expect(outcomes.filter { $0 == "stale" }.count <= 1, "\(journal): \(outcomes)")
    }

    @Test("A writer's exclusive lock fails the read within the bounded busy timeout, then reads recover")
    func lockedDatabase() throws {
        let fixture = try BugHuntV2(journal: "DELETE")
        try fixture.seedWorking()
        let reader = T3Database(databasePath: fixture.path)
        defer { reader.close() }
        #expect(try reader.fetchThreads().count == 1)
        try fixture.execute("BEGIN EXCLUSIVE; UPDATE orchestration_v2_projection_threads SET title = 'X';")
        let started = Date()
        #expect(throws: T3DatabaseError.self) { try reader.fetchThreads() }
        #expect(Date().timeIntervalSince(started) < 5)
        try fixture.execute("COMMIT;")
        #expect(try reader.fetchThreads().first?.title == "X")
    }

    @Test("A running agent row whose parent is archived reaches the reader as an orphan with subagentRunning")
    func archivedParentOrphansRunningAgent() throws {
        let fixture = try BugHuntV2()
        try fixture.execute("""
        INSERT INTO orchestration_v2_projection_threads (thread_id, title, archived_at) VALUES ('p', 'Parent', '2026-10-28T08:01:00Z');
        INSERT INTO orchestration_v2_projection_threads (thread_id, title) VALUES ('p:child', 'Workflow agent');
        INSERT INTO orchestration_v2_projection_subagents VALUES ('s1', 'p', 'p:child', 'running');
        """)
        let reader = T3Database(databasePath: fixture.path)
        defer { reader.close() }
        let records = try reader.fetchThreads()
        let child = try #require(records.first)
        #expect(records.count == 1)
        #expect(child.parentThreadId == "p" && child.subagentRunning && child.runningSubagentCount == 0)
        let derived = StateDeriver.deriveSummary(from: child, now: base, existingSummary: nil, hadReadGap: false)
        #expect(ThreadGroups.make([derived]).first?.rollup == .working)
        let work = evaluate([summary("p:child", .working, runtime: "running", parent: "p")], now: at(-10))
        #expect(evaluate([derived], now: at(0), memory: work.memory).memory.stoppedAt == nil)
        #expect(AfterWorkSleepRule.threadBlocker(threads: [derived], health: .ok(at: base)) == "agents running")
    }
}
