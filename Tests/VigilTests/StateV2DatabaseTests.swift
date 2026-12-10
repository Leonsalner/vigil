import Combine
import Foundation
import SQLite3
import Testing
@testable import Vigil

private final class StateV2Fixture {
    let directory: URL
    let path: String
    let writer: OpaquePointer

    init(directory: URL? = nil, name: String = "statev2.sqlite", v2: Bool = true) throws {
        self.directory = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        path = self.directory.appendingPathComponent(name).path
        var db: OpaquePointer?
        let code = sqlite3_open(path, &db)
        guard code == SQLITE_OK, let db else {
            throw T3DatabaseError.openFailed(code: code, message: "Fixture open failed")
        }
        writer = db
        try execute("PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0;")
        try execute(v2 ? Self.schema : Self.legacySchema)
    }

    deinit { sqlite3_close(writer) }

    func execute(_ sql: String) throws {
        let code = sqlite3_exec(writer, sql, nil, nil, nil)
        guard code == SQLITE_OK else {
            throw T3DatabaseError.stepFailed(code: code, message: String(cString: sqlite3_errmsg(writer)))
        }
    }

    func seedWorkingChild() throws {
        try execute("""
        INSERT INTO projection_projects VALUES ('p', 'Project');
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title)
          VALUES ('parent', 'p', 'Parent'), ('parent:child', 'p', 'Child');
        INSERT INTO orchestration_v2_projection_provider_sessions VALUES ('session', 'parent', 'ready');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('provider-child', 'parent:child', 'session', 'active');
        INSERT INTO orchestration_v2_projection_provider_turns
          VALUES ('turn', 'parent:child', 'provider-child', 1, 'running', '2026-10-23T10:00:00Z', NULL);
        """)
    }

    func addSubagents(_ rows: [(parent: String, child: String?, status: String)] = []) throws {
        try execute(Self.subagentsSchema)
        for (index, row) in rows.enumerated() {
            let child = row.child.map { "'\($0)'" } ?? "NULL"
            try execute("INSERT INTO orchestration_v2_projection_subagents VALUES ('s\(index)', '\(row.parent)', \(child), '\(row.status)');")
        }
    }

    static let subagentsSchema = """
    CREATE TABLE orchestration_v2_projection_subagents (
      subagent_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, child_thread_id TEXT, status TEXT NOT NULL);
    """

    // Preserve projection keys; nullable statuses allow compatibility-failure fixtures.
    static let schema = """
    CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT);
    CREATE TABLE orchestration_v2_projection_threads (
      thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT NOT NULL,
      updated_at TEXT DEFAULT '2026-10-23T10:00:00Z', archived_at TEXT, deleted_at TEXT,
      active_provider_thread_id TEXT, payload_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE orchestration_v2_projection_provider_sessions (
      provider_session_id TEXT PRIMARY KEY, thread_id TEXT, status TEXT);
    CREATE TABLE orchestration_v2_projection_provider_threads (
      provider_thread_id TEXT PRIMARY KEY, thread_id TEXT, provider_session_id TEXT, status TEXT);
    CREATE TABLE orchestration_v2_projection_provider_turns (
      provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL,
      ordinal INTEGER NOT NULL, status TEXT, started_at TEXT, completed_at TEXT,
      UNIQUE(provider_thread_id, ordinal));
    CREATE INDEX turns_thread ON orchestration_v2_projection_provider_turns(thread_id);
    CREATE TABLE orchestration_v2_projection_runtime_requests (
      runtime_request_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, kind TEXT, status TEXT, resolved_at TEXT);
    CREATE INDEX requests_thread_status ON orchestration_v2_projection_runtime_requests(thread_id, status);
    CREATE TABLE orchestration_v2_projection_plans (
      plan_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, kind TEXT, status TEXT);
    CREATE INDEX plans_thread ON orchestration_v2_projection_plans(thread_id);
    """

    static let legacySchema = """
    CREATE TABLE IF NOT EXISTS projection_projects (project_id TEXT PRIMARY KEY, title TEXT);
    CREATE TABLE projection_threads (
      thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT, updated_at TEXT, snoozed_until TEXT,
      deleted_at TEXT, archived_at TEXT, pending_approval_count INTEGER DEFAULT 0,
      pending_user_input_count INTEGER DEFAULT 0, has_actionable_proposed_plan INTEGER DEFAULT 0);
    CREATE TABLE projection_turns (
      turn_id TEXT PRIMARY KEY, thread_id TEXT, state TEXT, requested_at TEXT, started_at TEXT, completed_at TEXT);
    CREATE TABLE provider_session_runtime (thread_id TEXT PRIMARY KEY, status TEXT);
    INSERT INTO projection_threads (thread_id, title) VALUES ('parent:child', 'Legacy child');
    INSERT INTO provider_session_runtime VALUES ('parent:child', 'stopped');
    """
}

@Suite("T3 statev2 reader")
struct StateV2DatabaseTests {
    @Test("Work path: the thread's worktreePath, else its project's root, else nil (1.1 phase 2)")
    func workPath() throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.seedWorkingChild()
        let reader = T3Database(databasePath: fixture.path)
        defer { reader.close() }
        // No workspace_root column (older T3): still reads, with no path.
        #expect(try reader.fetchThreads().allSatisfy { $0.workPath == nil })
        reader.close()
        try fixture.execute("""
        ALTER TABLE projection_projects ADD COLUMN workspace_root TEXT;
        UPDATE projection_projects SET workspace_root = '/repo';
        UPDATE orchestration_v2_projection_threads SET payload_json = '{"worktreePath":"/wt/child"}' WHERE thread_id = 'parent:child';
        UPDATE orchestration_v2_projection_threads SET payload_json = '{"worktreePath":null}' WHERE thread_id = 'parent';
        """)
        let records = try reader.fetchThreads()
        #expect(records.first { $0.threadId == "parent:child" }?.workPath == "/wt/child")
        #expect(records.first { $0.threadId == "parent" }?.workPath == "/repo")
    }

    @Test("A delegated child's own running turn and shared ready session confirm work")
    func runningChild() throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.seedWorkingChild()
        let reader = T3Database(databasePath: fixture.path)
        defer { reader.close() }
        let records = try reader.fetchThreads()
        let child = try #require(records.first { $0.threadId == "parent:child" })
        let summary = StateDeriver.deriveSummary(from: child, now: Date(), existingSummary: nil, hadReadGap: false)
        #expect(records.count == 2)
        #expect(summary.isConfirmedWorking)
        #expect(summary.runtimeStatus == "running")
        #expect(summary.displayProject == "Project")
        #expect(child.runningSinceString == "2026-10-23T10:00:00Z")
    }

    @Test("Only the running turn's active provider thread and usable linked session corroborate work")
    func runtimeMatrix() throws {
        let mutations: [(String, Bool)] = [
            ("", true),
            ("UPDATE orchestration_v2_projection_provider_sessions SET status = 'running';", true),
            ("UPDATE orchestration_v2_projection_threads SET active_provider_thread_id = 'unrelated';", true),
            (StateV2Fixture.legacySchema, true),
            ("DELETE FROM orchestration_v2_projection_provider_turns;", false),
            ("DELETE FROM orchestration_v2_projection_provider_threads;", false),
            ("UPDATE orchestration_v2_projection_provider_threads SET thread_id = 'parent';", false),
            ("UPDATE orchestration_v2_projection_provider_threads SET status = 'idle';", false),
            ("UPDATE orchestration_v2_projection_provider_threads SET provider_session_id = 'missing';", false),
            ("DELETE FROM orchestration_v2_projection_provider_sessions;", false),
            ("UPDATE orchestration_v2_projection_provider_sessions SET status = 'stopped'; INSERT INTO orchestration_v2_projection_provider_sessions VALUES ('unrelated', 'parent:child', 'ready');", false)
        ] + ["starting", "waiting", "stopped", "error", "future"].map {
            ("UPDATE orchestration_v2_projection_provider_sessions SET status = '\($0)';", false)
        } + [("UPDATE orchestration_v2_projection_provider_sessions SET status = NULL;", false),
             ("UPDATE orchestration_v2_projection_provider_threads SET status = X'0102';", false)]

        for (mutation, expected) in mutations {
            let fixture = try StateV2Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            try fixture.seedWorkingChild()
            try fixture.execute(mutation)
            let reader = T3Database(databasePath: fixture.path)
            defer { reader.close() }
            let child = try #require(reader.fetchThreads().first { $0.threadId == "parent:child" })
            let summary = StateDeriver.deriveSummary(from: child, now: Date(), existingSummary: nil, hadReadGap: false)
            #expect(summary.isConfirmedWorking == expected, "Mutation: \(mutation)")
            #expect(child.runtimeStatus == (expected ? "running" : nil))
            #expect(summary.state == (child.hasRunning ? .working : .idle))
        }
    }

    @Test("Requests and plans preserve unknown, waiting, working precedence")
    func attentionMatrix() throws {
        let humanKinds = ["command", "file-read", "file-change", "mcp-elicitation", "permission", "user_input"]
        var cases: [(String, ThreadState, Int, Int, Bool)] = humanKinds.map { kind in
            ("INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', '\(kind)', 'pending', NULL);",
             .waiting, kind == "user_input" ? 0 : 1, kind == "user_input" ? 1 : 0, false)
        }
        for status in ["resolved", "expired", "cancelled"] {
            cases.append(("INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', 'unfamiliar-history', '\(status)', NULL);", .working, 0, 0, false))
        }
        for kind in ["dynamic_tool_call", "auth_refresh"] {
            cases.append(("INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', '\(kind)', 'pending', NULL);", .working, 0, 0, false))
        }
        cases += [
            ("INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', 'command', 'pending', '2026-10-23T11:00:00Z');", .working, 0, 0, false),
            ("INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', 'future', 'pending', NULL);", .unknown(reason: "unrecognised turn state: request-kind:future"), 0, 0, false),
            ("INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', NULL, 'pending', NULL);", .unknown(reason: "unrecognised turn state: request-kind:null"), 0, 0, false),
            ("INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', 'command', 'future', '2026-10-23T11:00:00Z');", .unknown(reason: "unrecognised turn state: request-status:future"), 0, 0, false),
            ("INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', 'command', NULL, NULL);", .unknown(reason: "unrecognised turn state: request-status:null"), 0, 0, false)
        ]
        for (kind, status, actionable) in [
            ("proposed_plan", "active", true), ("todo_list", "active", false),
            ("proposed_plan", "draft", false), ("proposed_plan", "completed", false),
            ("proposed_plan", "superseded", false)
        ] {
            cases.append(("INSERT INTO orchestration_v2_projection_plans VALUES ('plan', 'parent:child', '\(kind)', '\(status)');", actionable ? .waiting : .working, 0, 0, actionable))
        }
        cases.append(("""
            INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', 'command', 'pending', NULL);
            INSERT INTO orchestration_v2_projection_provider_turns VALUES ('future', 'parent:child', 'provider-child', 2, 'future', NULL, NULL);
            """, .unknown(reason: "unrecognised turn state: future"), 1, 0, false))

        for (sql, state, approvals, inputs, plan) in cases {
            let fixture = try StateV2Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            try fixture.seedWorkingChild()
            try fixture.execute(sql)
            let reader = T3Database(databasePath: fixture.path)
            defer { reader.close() }
            let records = try reader.fetchThreads()
            let child = try #require(records.first { $0.threadId == "parent:child" })
            #expect(records.count == 2)
            #expect(StateDeriver.deriveState(from: child) == state, "Case: \(sql)")
            #expect(child.pendingApprovalCount == approvals)
            #expect(child.pendingUserInputCount == inputs)
            #expect(child.hasActionableProposedPlan == plan)
        }
    }

    @Test("Terminal and unknown turn states keep their existing meaning")
    func turnStates() throws {
        for status in ["completed", "failed", "interrupted", "cancelled", "pending", "future", "null"] {
            let fixture = try StateV2Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            try fixture.seedWorkingChild()
            let value = status == "null" ? "NULL" : "'\(status)'"
            try fixture.execute("UPDATE orchestration_v2_projection_provider_turns SET status = \(value);")
            let reader = T3Database(databasePath: fixture.path)
            defer { reader.close() }
            let child = try #require(reader.fetchThreads().first { $0.threadId == "parent:child" })
            let unknown = ["pending", "future", "null"].contains(status)
            #expect(StateDeriver.deriveState(from: child) == (unknown ? .unknown(reason: "unrecognised turn state: \(status)") : .idle))
            #expect(!child.hasRunning)
            #expect(child.runtimeStatus == nil)
        }
    }

    @Test("Pending supersession compares ordinals only on the same provider thread")
    func pendingSupersession() throws {
        let cases: [(String, String, Int, String, String, ThreadState)] = [
            ("parent:child", "provider-child", 2, "completed", "'2026-10-23T11:00:00Z'", .idle),
            ("parent:child", "provider-child", 2, "failed", "'2026-10-23T11:00:00Z'", .idle),
            ("parent:child", "provider-child", 2, "interrupted", "'2026-10-23T11:00:00Z'", .idle),
            ("parent:child", "provider-child", 2, "cancelled", "'2026-10-23T11:00:00Z'", .idle),
            ("parent:child", "other-provider", 2, "running", "NULL", .working),
            ("parent:child", "other-provider", 2, "completed", "'2026-10-23T11:00:00Z'", .unknown(reason: "unrecognised turn state: pending")),
            ("parent:child", "provider-child", 0, "completed", "'2026-10-23T11:00:00Z'", .unknown(reason: "unrecognised turn state: pending")),
            ("parent:child", "provider-child", 2, "completed", "NULL", .unknown(reason: "unrecognised turn state: pending")),
            ("parent", "provider-child", 2, "completed", "'2026-10-23T11:00:00Z'", .unknown(reason: "unrecognised turn state: pending"))
        ]
        for (thread, provider, ordinal, status, completed, expected) in cases {
            let fixture = try StateV2Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            try fixture.seedWorkingChild()
            try fixture.execute("""
            UPDATE orchestration_v2_projection_provider_turns SET status = 'pending';
            INSERT INTO orchestration_v2_projection_provider_turns
              VALUES ('later', '\(thread)', '\(provider)', \(ordinal), '\(status)', NULL, \(completed));
            """)
            let reader = T3Database(databasePath: fixture.path)
            defer { reader.close() }
            let child = try #require(reader.fetchThreads().first { $0.threadId == "parent:child" })
            #expect(StateDeriver.deriveState(from: child) == expected)
        }
    }

    @Test("Multiple turns, requests and shared sessions produce one row per app thread")
    func cardinalityAndExclusions() throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.seedWorkingChild()
        try fixture.execute("""
        INSERT INTO orchestration_v2_projection_provider_turns VALUES
          ('earlier', 'parent:child', 'provider-child', 0, 'running', '2026-10-23T09:00:00Z', NULL);
        INSERT INTO orchestration_v2_projection_runtime_requests VALUES
          ('r1', 'parent:child', 'command', 'pending', NULL),
          ('r2', 'parent:child', 'permission', 'pending', NULL),
          ('r3', 'parent:child', 'user_input', 'pending', NULL);
        INSERT INTO orchestration_v2_projection_threads (thread_id, title, project_id, archived_at, deleted_at) VALUES
          ('archived:child', 'Archived', NULL, '2026-10-23', NULL),
          ('deleted:child', 'Deleted', NULL, NULL, '2026-10-23'),
          ('missing-project', 'Missing project', 'missing', NULL, NULL),
          ('no-project', 'No project', NULL, NULL, NULL);
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('provider-parent', 'parent', 'session', 'active');
        INSERT INTO orchestration_v2_projection_provider_turns VALUES
          ('parent-turn', 'parent', 'provider-parent', 1, 'running', NULL, NULL);
        """)
        let reader = T3Database(databasePath: fixture.path)
        defer { reader.close() }
        let records = try reader.fetchThreads()
        #expect(Set(records.map(\.threadId)) == ["parent", "parent:child", "missing-project", "no-project"])
        #expect(records.count == 4)
        let child = try #require(records.first { $0.threadId == "parent:child" })
        #expect(child.pendingApprovalCount == 2)
        #expect(child.pendingUserInputCount == 1)
        #expect(child.runningSinceString == "2026-10-23T09:00:00Z")
        #expect(StateDeriver.deriveState(from: child) == .waiting)
        let summaries = records.map { StateDeriver.deriveSummary(from: $0, now: Date(), existingSummary: nil, hadReadGap: false) }
        #expect(summaries.first { $0.threadId == "parent" }?.isConfirmedWorking == true)
        #expect(summaries.first { $0.threadId == "parent" }?.runningSince == nil)
        #expect(summaries.first { $0.threadId == "missing-project" }?.displayProject == "missing")
        #expect(summaries.first { $0.threadId == "no-project" }?.displayProject == "No Project")
    }

    @Test("Malformed snooze JSON and non-string scalars fail without hiding the last good source")
    func snoozeValidation() throws {
        for payload in ["not-json", "{", "{\"snoozedUntil\":{}}", "{\"snoozedUntil\":[]}",
                        "{\"snoozedUntil\":true}", "{\"snoozedUntil\":false}", "{\"snoozedUntil\":123}"] {
            let fixture = try StateV2Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            try fixture.seedWorkingChild()
            try fixture.execute("UPDATE orchestration_v2_projection_threads SET payload_json = '\(payload)';")
            let reader = T3Database(databasePath: fixture.path)
            defer { reader.close() }
            #expect(throws: T3DatabaseError.self) { try reader.fetchThreads() }
            try fixture.execute("UPDATE orchestration_v2_projection_threads SET payload_json = '{\"snoozedUntil\":null}';")
            #expect(try reader.fetchThreads().allSatisfy { $0.snoozedUntilString == nil })
        }
    }

    @Test("Lineage names the parent; the subagents table is the fallback and counts running agents")
    func lineageAndSubagents() throws {
        let lineage = #"{"lineage":{"parentThreadId":"parent","relationshipToParent":"subagent","rootThreadId":"parent"}}"#
        let cases: [(payload: String, subagents: [(parent: String, child: String?, status: String)]?, parent: String?)] = [
            (lineage, nil, "parent"),
            (lineage, [("other", "parent:child", "completed")], "parent"),
            (#"{"lineage":{"parentThreadId":null,"relationshipToParent":null}}"#, [("parent", "parent:child", "completed")], "parent"),
            (#"{"lineage":{"parentThreadId":"parent","relationshipToParent":"fork"}}"#, nil, nil),
            (#"{"lineage":{"parentThreadId":5,"relationshipToParent":"subagent"}}"#, nil, nil),
            ("{}", [], nil),
        ]
        for (payload, subagents, parent) in cases {
            let fixture = try StateV2Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            try fixture.seedWorkingChild()
            try fixture.execute("UPDATE orchestration_v2_projection_threads SET payload_json = '\(payload)' WHERE thread_id = 'parent:child';")
            if let subagents { try fixture.addSubagents(subagents) }
            let reader = T3Database(databasePath: fixture.path)
            defer { reader.close() }
            let child = try #require(reader.fetchThreads().first { $0.threadId == "parent:child" })
            #expect(child.parentThreadId == parent, "Payload: \(payload)")
            #expect(child.runningSubagentCount == 0)
        }
    }

    @Test("Pending, running and waiting subagent rows count (B13); a missing table reads as none")
    func runningSubagents() throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.seedWorkingChild()
        try fixture.addSubagents([
            ("parent", "parent:child", "running"), ("parent", "workflow", "running"), ("parent", nil, "running"),
            ("parent", "done", "completed"), ("parent", "stopped", "interrupted"), ("parent", "failed", "failed"),
            ("parent", "queued", "pending"), ("parent", "held", "waiting"),
        ])
        let reader = T3Database(databasePath: fixture.path)
        defer { reader.close() }
        let records = try reader.fetchThreads()
        let parent = try #require(records.first { $0.threadId == "parent" })
        let child = try #require(records.first { $0.threadId == "parent:child" })
        #expect(parent.runningSubagentCount == 5)
        #expect(parent.parentThreadId == nil && !parent.subagentRunning)
        #expect(child.subagentRunning && child.parentThreadId == "parent")

        let bare = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: bare.directory) }
        try bare.seedWorkingChild()
        let bareReader = T3Database(databasePath: bare.path)
        defer { bareReader.close() }
        for record in try bareReader.fetchThreads() {
            #expect(record.runningSubagentCount == 0 && !record.subagentRunning && record.parentThreadId == nil)
        }

        let legacy = try StateV2Fixture(name: "state.sqlite", v2: false)
        defer { try? FileManager.default.removeItem(at: legacy.directory) }
        let legacyReader = T3Database(databasePath: legacy.path)
        defer { legacyReader.close() }
        let old = try #require(legacyReader.fetchThreads().first)
        #expect(old.parentThreadId == nil && old.runningSubagentCount == 0 && !old.subagentRunning)
    }

    @Test("A delegated agent's active plan is its result; its approvals and questions still need you")
    func delegatedPlan() throws {
        let lineage = #"{"lineage":{"parentThreadId":"parent","relationshipToParent":"subagent","rootThreadId":"parent"}}"#
        for (thread, extra, expected) in [
            ("parent:child", "", ThreadState.working),
            ("parent", "", .waiting),
            ("parent:child", "INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', 'permission', 'pending', NULL);", .waiting),
            ("parent:child", "INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'parent:child', 'user_input', 'pending', NULL);", .waiting),
        ] {
            let fixture = try StateV2Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            try fixture.seedWorkingChild()
            try fixture.execute("""
            UPDATE orchestration_v2_projection_threads SET payload_json = '\(lineage)' WHERE thread_id = 'parent:child';
            INSERT INTO orchestration_v2_projection_plans VALUES ('plan', '\(thread)', 'proposed_plan', 'active');
            \(extra)
            """)
            let reader = T3Database(databasePath: fixture.path)
            defer { reader.close() }
            let record = try #require(reader.fetchThreads().first { $0.threadId == thread })
            #expect(StateDeriver.deriveState(from: record) == expected, "Case: \(thread) \(extra)")
            let summary = StateDeriver.deriveSummary(from: record, now: Date(), existingSummary: nil, hadReadGap: false)
            #expect(summary.hasActionableProposedPlan == (thread == "parent"))
        }
    }

    @Test("Missing required tables or columns fail even with no thread rows")
    func requiredSchema() throws {
        for mutation in [
            "DROP TABLE orchestration_v2_projection_provider_turns;",
            "DROP TABLE orchestration_v2_projection_provider_threads;",
            "DROP TABLE orchestration_v2_projection_provider_sessions;",
            "DROP TABLE orchestration_v2_projection_runtime_requests;",
            "DROP TABLE orchestration_v2_projection_plans;",
            "DROP TABLE projection_projects;",
            "ALTER TABLE orchestration_v2_projection_threads DROP COLUMN payload_json;",
            "ALTER TABLE orchestration_v2_projection_provider_turns DROP COLUMN completed_at;",
            "ALTER TABLE orchestration_v2_projection_provider_threads DROP COLUMN provider_session_id;"
        ] {
            let fixture = try StateV2Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            try fixture.execute(mutation)
            let reader = T3Database(databasePath: fixture.path)
            defer { reader.close() }
            #expect(throws: T3DatabaseError.self) { try reader.fetchThreads() }
        }
    }

    @Test("Present v2 is required; explicit paths stay pinned and any v2 marker forbids legacy fallback")
    func sourceSelection() throws {
        let legacy = try StateV2Fixture(name: "state.sqlite", v2: false)
        defer { try? FileManager.default.removeItem(at: legacy.directory) }
        let reader = T3Database(userdataDirectory: legacy.directory.path)
        let explicit = T3Database(databasePath: legacy.path)
        defer { reader.close(); explicit.close() }
        #expect(reader.databasePath == legacy.path)
        #expect(try reader.fetchThreads().first?.title == "Legacy child")
        #expect(try explicit.fetchThreads().first?.title == "Legacy child")

        let v2Path = legacy.directory.appendingPathComponent("statev2.sqlite")
        try "invalid v2".write(to: v2Path, atomically: true, encoding: .utf8)
        #expect(throws: T3DatabaseError.self) { try reader.fetchThreads() }
        #expect(reader.databasePath == v2Path.path)
        #expect(try explicit.fetchThreads().first?.title == "Legacy child")
        try FileManager.default.removeItem(at: v2Path)
        let v2 = try StateV2Fixture(directory: legacy.directory)
        #expect(try reader.fetchThreads().isEmpty)
        try v2.seedWorkingChild()
        try v2.execute(StateV2Fixture.legacySchema)
        #expect(try reader.fetchThreads().first { $0.threadId == "parent:child" }?.runtimeStatus == "running")
        let explicitV2 = T3Database(databasePath: v2.path)
        defer { explicitV2.close() }
        #expect(try explicitV2.fetchThreads().count == 2)

        try legacy.execute("CREATE TABLE orchestration_v2_projection_marker (id TEXT);")
        #expect(throws: T3DatabaseError.self) { try explicit.fetchThreads() }
        try legacy.execute("DROP TABLE orchestration_v2_projection_marker;")
        #expect(try explicit.fetchThreads().first?.title == "Legacy child")

        try v2.execute("DROP TABLE orchestration_v2_projection_plans;")
        #expect(throws: T3DatabaseError.self) { try reader.fetchThreads() }
        #expect(throws: T3DatabaseError.self) { try explicitV2.fetchThreads() }
        try v2.execute("CREATE TABLE orchestration_v2_projection_plans (plan_id TEXT PRIMARY KEY, thread_id TEXT, kind TEXT, status TEXT);")
        #expect(try reader.fetchThreads().count == 2)
    }

    @Test("A default v2 file with only legacy tables must fail, not return stale rows")
    func legacyOnlyV2Path() throws {
        let fixture = try StateV2Fixture(v2: false)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let reader = T3Database(userdataDirectory: fixture.directory.path)
        defer { reader.close() }
        #expect(throws: T3DatabaseError.self) { try reader.fetchThreads() }
    }

    @Test("Read-only v2 polls observe commits still in WAL without creating missing files")
    func walAndReadOnly() throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.seedWorkingChild()
        let reader = T3Database(databasePath: fixture.path)
        defer { reader.close() }
        #expect(try reader.fetchThreads().first { $0.threadId == "parent:child" }?.hasRunning == true)
        try fixture.execute("UPDATE orchestration_v2_projection_provider_turns SET status = 'completed', completed_at = '2026-10-23T11:00:00Z';")
        let wal = try FileManager.default.attributesOfItem(atPath: fixture.path + "-wal")
        #expect((wal[.size] as? UInt64 ?? 0) > 0)
        #expect(try reader.fetchThreads().first { $0.threadId == "parent:child" }?.hasRunning == false)

        let connection = try #require(Mirror(reflecting: reader).children.first { $0.label == "db" }?.value as? OpaquePointer)
        #expect(sqlite3_db_readonly(connection, "main") == 1)
        #expect(sqlite3_exec(connection, "DELETE FROM orchestration_v2_projection_threads;", nil, nil, nil) == SQLITE_READONLY)
        let missingPath = fixture.directory.appendingPathComponent("missing.sqlite").path
        let missing = T3Database(databasePath: missingPath)
        #expect(throws: T3DatabaseError.databaseNotFound(path: missingPath)) { try missing.fetchThreads() }
        #expect(!FileManager.default.fileExists(atPath: missingPath))
    }

    @MainActor
    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "Timed out waiting for a fixture poll")
    }

    @Test("Live acceptance compares one snapshot while a turn completes in WAL")
    func liveAcceptanceSnapshot() throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.seedWorkingChild()
        try fixture.addSubagents()
        // The full query (as explained by the live check) reads the B13 roster column.
        try fixture.execute("ALTER TABLE orchestration_v2_projection_provider_threads ADD COLUMN payload_json TEXT NOT NULL DEFAULT '{}';")
        // ...and the project root behind the CLI's thread matching (1.1 phase 2).
        try fixture.execute("ALTER TABLE projection_projects ADD COLUMN workspace_root TEXT;")
        let reader = T3Database(databasePath: fixture.path)
        defer { reader.close() }
        try LiveAcceptanceTests().verifyWorkingSnapshot(reader: reader) {
            try fixture.execute("UPDATE orchestration_v2_projection_provider_turns SET status = 'completed', completed_at = '2026-10-23T11:00:00Z';")
        }
        let child = try #require(reader.fetchThreads().first { $0.threadId == "parent:child" })
        #expect(!child.hasRunning)
        #expect(child.runtimeStatus == nil)
    }

    @Test("A legacy-to-v2 switch preserves same-ID observation timing and uses v2 snoozes")
    @MainActor
    func migrationContinuity() async throws {
        let legacy = try StateV2Fixture(name: "state.sqlite", v2: false)
        defer { try? FileManager.default.removeItem(at: legacy.directory) }
        try legacy.execute("UPDATE projection_threads SET snoozed_until = '2099-01-01T00:00:00Z';")
        let reader = T3Database(userdataDirectory: legacy.directory.path)
        let store = ThreadStore(database: reader,
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 1) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { BatteryReading(percent: 90, isOnBatteryPower: true) }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("SleepDisabled 0\n".utf8)) }))
        defer { store.stop() }
        store.pollNow()
        try await waitFor { store.health.isHealthy }
        let original = try #require(store.threads.first)
        #expect(original.isMuted)
        let v2 = try StateV2Fixture(directory: legacy.directory)
        try v2.seedWorkingChild()
        try v2.execute("DELETE FROM orchestration_v2_projection_provider_turns;")
        store.pollNow()
        try await waitFor { store.threads.contains { $0.title == "Child" } }
        let migrated = try #require(store.threads.first { $0.threadId == original.threadId })
        #expect(migrated.observedStateSince == original.observedStateSince)
        #expect(!migrated.isMuted)
        #expect(migrated.state == .idle)
        #expect(reader.databasePath == v2.path)
        #expect(store.readProblem == nil)
    }

    @Test("Confirmed snoozed child holds Automatic through grace or bounded failed-read recovery", arguments: [false, true])
    @MainActor
    func automaticLifecycle(failRead: Bool) async throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.seedWorkingChild()
        try fixture.execute("""
        UPDATE orchestration_v2_projection_threads SET payload_json = '{"snoozedUntil":"2099-01-01T00:00:00Z"}';
        INSERT INTO orchestration_v2_projection_provider_turns VALUES
          ('parent-turn', 'parent', 'provider-parent', 1, 'completed', NULL, '2026-10-23T09:00:00Z');
        """)
        var creates = 0
        var releases = 0
        let assertion = PowerAssertionController(operations: .init(
            create: { _ in creates += 1; return (0, 77) },
            rename: { _, _ in 0 },
            release: { _ in releases += 1; return 0 }))
        var sleepDisabled = "0"
        var writes: [String] = []
        let closedLid = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" {
                sleepDisabled = arguments.last!
                writes.append(sleepDisabled)
                return (0, Data())
            }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        })
        closedLid.enabled = true
        let store = ThreadStore(database: T3Database(databasePath: fixture.path), powerAssertion: assertion,
            batteryMonitor: BatteryMonitor(reader: { BatteryReading(percent: 90, isOnBatteryPower: true) }),
            closedLid: closedLid, releaseSleep: ReleaseSleepController(operations: FakeReleaseSleep.inert))
        store.pollInterval = 60
        store.start()
        defer { store.stop() }
        try await waitFor { store.health.isHealthy }
        #expect(store.hold == .automatic)
        #expect(store.keepAwakeDecision.reason == .working(count: 1))
        #expect(store.threads.first { $0.threadId == "parent:child" }?.isConfirmedWorking == true)
        #expect(StateDeriver.attentionThreads(store.threads).isEmpty)
        #expect(closedLid.state == .active)
        #expect(assertion.assertionID == 77)

        let lastGood = store.health
        if failRead {
            try fixture.execute("UPDATE orchestration_v2_projection_threads SET payload_json = '{broken';")
        } else {
            try fixture.execute("UPDATE orchestration_v2_projection_provider_turns SET status = 'completed', completed_at = '2026-10-23T11:00:00Z';")
        }
        store.pollNow()
        try await waitFor { store.health != lastGood }
        let deadline: Date
        if failRead {
            #expect(store.readProblem == .unreadable)
            if case .stale = store.health {} else { Issue.record("Expected stale health") }
            #expect(store.aggregateState == .unknown)
            #expect(store.threads.first { $0.threadId == "parent:child" }?.isConfirmedWorking == true)
            guard case .unknownRetry(let until) = store.keepAwakeDecision.reason else {
                Issue.record("Expected bounded unknown retry"); return
            }
            deadline = until
        } else {
            guard case .stopGrace(let until, let waiting) = store.keepAwakeDecision.reason else {
                Issue.record("Expected the existing stop grace"); return
            }
            #expect(!waiting)
            deadline = until
        }
        #expect(store.keepAwakeDecision.hold)
        #expect(closedLid.state == .active)
        // Launch (feature off, already 0) writes nothing; enabling writes 0, the hold writes 1.
        #expect(writes == ["0", "1"])
        #expect(creates == 1)
        store.evaluateKeepAwake(now: deadline)
        #expect(store.keepAwakeDecision.release == (failRead ? .unknownExpired : .stopGraceExpired))
        #expect(closedLid.state == .inactive)
        #expect(assertion.assertionID == nil)
        #expect(writes == ["0", "1", "0"])
        #expect(releases == 1)
        store.evaluateKeepAwake(now: deadline.addingTimeInterval(1))
        #expect(!store.keepAwakeDecision.hold)
        #expect(creates == 1)
        if failRead {
            try fixture.execute("UPDATE orchestration_v2_projection_threads SET payload_json = '{}';")
            store.pollNow()
            try await waitFor { store.health.isHealthy }
            #expect(store.readProblem == nil)
            #expect(store.keepAwakeDecision.reason == .working(count: 1))
        }
    }

    enum AfterWorkCase: CaseIterable { case fires, settingOff, newWork, failedRead }

    @Test("Finished work arms after-work sleep and requests once on a fresh read after the screen is off",
          arguments: AfterWorkCase.allCases)
    @MainActor
    func afterWorkSleep(_ scenario: AfterWorkCase) async throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.seedWorkingChild()
        try fixture.execute("""
        INSERT INTO orchestration_v2_projection_provider_turns VALUES
          ('parent-turn', 'parent', 'provider-parent', 1, 'completed', NULL, '2026-10-23T09:00:00Z');
        """)
        let f = FakeReleaseSleep()
        f.lidClosed = false
        let store = ThreadStore(database: T3Database(databasePath: fixture.path),
            powerAssertion: PowerAssertionController(operations: .init(
                create: { _ in (0, 77) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { BatteryReading(percent: 90, isOnBatteryPower: false) }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }),
            releaseSleep: f.controller)
        store.afterWorkSleepEnabled = scenario != .settingOff
        store.pollInterval = 60
        // Every poll result sets `health` once, healthy or not; count them to wait for exactly one read.
        final class Reads { var count = 0 }
        let reads = Reads()
        let subscription = store.$health.dropFirst().sink { _ in reads.count += 1 }
        defer { subscription.cancel() }
        func poll() async throws {
            let before = reads.count
            store.pollNow()
            try await waitFor { reads.count > before }
        }
        store.start()
        defer { store.stop() }
        try await waitFor { store.keepAwakeDecision.reason == .working(count: 1) }

        try fixture.execute("UPDATE orchestration_v2_projection_provider_turns SET status = 'completed', completed_at = '2026-10-23T11:00:00Z';")
        try await poll()
        guard case .stopGrace(let deadline, _)? = store.keepAwakeDecision.reason else {
            Issue.record("expected the stop grace, got \(String(describing: store.keepAwakeDecision.reason))")
            return
        }

        // Time away runs on PS1's monotonic clock (the fake's `uptime`), so the store's wall-clock
        // `now` jumping to the deadline and back to real time on the next poll cannot affect it.
        f.uptime = 1_000
        store.evaluateKeepAwake(now: deadline)
        #expect(store.keepAwakeDecision.release == .stopGraceExpired)
        #expect(f.controller.afterWork.state == (scenario == .settingOff ? .idle : .armed(since: deadline)))
        f.uptime = 1_001
        store.evaluateKeepAwake(now: deadline.addingTimeInterval(1))
        #expect(f.sleeps == 0)

        switch scenario {
        case .fires, .settingOff:
            break
        case .newWork:
            try fixture.execute("""
            INSERT INTO orchestration_v2_projection_provider_turns
              VALUES ('turn-2', 'parent:child', 'provider-child', 2, 'running', '2026-10-23T12:00:00Z', NULL);
            """)
        case .failedRead:
            try fixture.execute("UPDATE orchestration_v2_projection_threads SET payload_json = '{broken';")
        }
        // 30 s away on the monotonic clock with 600 s idle: still away.
        f.uptime = 1_030
        try await poll()
        #expect(f.sleeps == (scenario == .fires ? 1 : 0))
        if scenario == .newWork { #expect(store.keepAwakeDecision.reason == .working(count: 1)) }
        if scenario == .failedRead { #expect(!store.health.isHealthy) }

        // A wake (or DarkWake) and another read with no new work never request again.
        store.handleWake()
        try await poll()
        #expect(f.sleeps == (scenario == .fires ? 1 : 0))
    }
}

// MARK: - B13 background roster

@MainActor
@Suite("T3 background roster (B13)")
struct BackgroundRosterTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// A parent whose turn finished, on a ready session, with `roster` as its provider thread's
    /// `pendingBackgroundTasks` (raw JSON for the whole payload when `payload` is set).
    private func read(roster: String? = nil, payload: String? = nil, session: String = "ready",
                      extra: String = "") throws -> [RawThreadRecord] {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let json = payload ?? roster.map { #"{"pendingBackgroundTasks":\#($0)}"# } ?? "{}"
        try fixture.execute("""
        ALTER TABLE orchestration_v2_projection_provider_threads ADD COLUMN payload_json TEXT NOT NULL DEFAULT '{}';
        INSERT INTO projection_projects VALUES ('p', 'Project');
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title) VALUES ('parent', 'p', 'Parent');
        INSERT INTO orchestration_v2_projection_provider_sessions VALUES ('session', 'parent', '\(session)');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('provider', 'parent', 'session', 'active', '\(json)');
        INSERT INTO orchestration_v2_projection_provider_turns
          VALUES ('turn', 'parent', 'provider', 1, 'completed', '2026-10-28T10:00:00Z', '2026-10-28T10:01:00Z');
        \(extra)
        """)
        let reader = T3Database(databasePath: fixture.path)
        defer { reader.close() }
        return try reader.fetchThreads()
    }

    private func summary(_ records: [RawThreadRecord], at now: Date, existing: ThreadSummary? = nil) throws -> ThreadSummary {
        let record = try #require(records.first { $0.threadId == "parent" })
        return StateDeriver.deriveSummary(from: record, now: now, existingSummary: existing, hadReadGap: false)
    }

    private func decision(_ threads: [ThreadSummary], now: Date) -> KeepAwakeDecision {
        KeepAwakePolicy.evaluate(KeepAwakeInputs(threads: threads, health: .ok(at: now), battery: nil, hold: .automatic,
                                                 settings: KeepAwakeSettings(), now: now, memory: KeepAwakeMemory()))
    }

    @Test("An empty or missing roster does nothing")
    func emptyRoster() throws {
        for roster in ["[]", nil] {
            let parent = try summary(read(roster: roster), at: t0)
            #expect(parent.state == .idle && !parent.isConfirmedWorking && parent.backgroundWorkCount == 0)
            #expect(!decision([parent], now: t0).hold)
        }
    }

    @Test("Subagent, monitor and background_task entries hold; the row says Running in background")
    func countedKinds() throws {
        for kind in ["subagent", "monitor", "background_task"] {
            let records = try read(roster: #"[{"taskId":"t1","kind":"\#(kind)","description":"never read"}]"#)
            #expect(records.first?.backgroundTasks == [BackgroundTask(taskId: "t1", kind: kind)])
            let parent = try summary(records, at: t0)
            #expect(parent.state == .working && parent.isConfirmedWorking, "Kind: \(kind)")
            #expect(decision([parent], now: t0).reason == .working(count: 1))
            #expect(ThreadRowText(parent, now: t0).secondary == "Project · Running in background")
            // No bound for these kinds.
            let later = try summary(records, at: t0.addingTimeInterval(10 * 3_600), existing: parent)
            #expect(later.isConfirmedWorking)
        }
    }

    @Test("An awaited command holds past 2 h; an unknown kind counts only when awaited")
    func awaited() throws {
        let records = try read(roster: #"[{"taskId":"c","kind":"command","awaited":true}]"#)
        let first = try summary(records, at: t0)
        let later = try summary(records, at: t0.addingTimeInterval(3 * 3_600), existing: first)
        #expect(first.isConfirmedWorking && later.isConfirmedWorking && !later.hasOverdueBackgroundCommand)

        #expect(try !summary(read(roster: #"[{"taskId":"f","kind":"future"}]"#), at: t0).isConfirmedWorking)
        #expect(try summary(read(roster: #"[{"taskId":"f","kind":"future","awaited":true}]"#), at: t0).isConfirmedWorking)
        // Only a JSON true is awaited.
        #expect(try read(roster: #"[{"taskId":"c","kind":"command","awaited":"true"}]"#).first?.backgroundTasks.first?.awaited == false)
    }

    @Test("An unflagged command holds, then stops after 2 h and shows the note")
    func unflaggedCommandBound() throws {
        let records = try read(roster: #"[{"taskId":"btyxkmggu","description":"sleep","kind":"command"}]"#)
        let first = try summary(records, at: t0)
        #expect(first.isConfirmedWorking && !first.hasOverdueBackgroundCommand)
        let almost = try summary(records, at: t0.addingTimeInterval(BackgroundWork.commandBound - 1), existing: first)
        #expect(almost.isConfirmedWorking)
        let past = try summary(records, at: t0.addingTimeInterval(BackgroundWork.commandBound), existing: almost)
        #expect(!past.isConfirmedWorking && past.state == .idle && past.hasOverdueBackgroundCommand)
        #expect(!decision([past], now: t0.addingTimeInterval(BackgroundWork.commandBound)).reason.map { $0 == .working(count: 1) }.isTrue)
        let lines = KeepAwakeNotes.lines(ended: nil, decision: .released(.allIdle, memory: KeepAwakeMemory()), blockers: [],
                                         sleepFailure: nil, overdueBackground: past.hasOverdueBackgroundCommand, now: t0)
        #expect(lines.map(\.text) == ["Background command running for over 2 h — not keeping awake"])
        // A new command id starts its own bound.
        let fresh = try summary(read(roster: #"[{"taskId":"other","kind":"command"}]"#), at: t0.addingTimeInterval(3 * 3_600), existing: past)
        #expect(fresh.isConfirmedWorking && !fresh.hasOverdueBackgroundCommand)
    }

    @Test("A dead session never holds; an idle provider thread with a roster on a live session does")
    func deadSession() throws {
        let roster = #"[{"taskId":"t1","kind":"subagent"}]"#
        for session in ["stopped", "error", "starting"] {
            let records = try read(roster: roster, session: session)
            #expect(records.first?.backgroundTasks.isEmpty == true)
            #expect(try !summary(records, at: t0).isConfirmedWorking)
        }
        // The turn has ended but the background work is still running (B13's main case).
        let idleThread = try read(roster: roster, extra: "UPDATE orchestration_v2_projection_provider_threads SET status = 'idle';")
        #expect(idleThread.first?.backgroundTasks.count == 1)
        #expect(try summary(idleThread, at: t0).isConfirmedWorking)
    }

    @Test("Malformed payload_json or entries are ignored and the read stays healthy")
    func malformed() throws {
        for payload in ["not json", #"{"pendingBackgroundTasks":"oops"}"#, #"{"pendingBackgroundTasks":{"kind":"subagent"}}"#,
                        #"{"pendingBackgroundTasks":["str",5,null,{"taskId":7,"kind":"subagent"},{"kind":"monitor"},{"taskId":"x","kind":3}]}"#] {
            let records = try read(payload: payload)
            #expect(records.count == 1, "Payload: \(payload)")
            #expect(records.first?.backgroundTasks.isEmpty == true, "Payload: \(payload)")
        }
    }

    @Test("Background work blocks PS1 and feeds B50 like turn work; an unhealthy read stays unknown")
    func ps1AndNesting() throws {
        let parent = try summary(read(roster: #"[{"taskId":"m","kind":"monitor"}]"#), at: t0)
        #expect(AfterWorkSleepRule.threadBlocker(threads: [parent], health: .ok(at: t0)) == "agent working")
        #expect(ThreadGroups.make([parent]).first?.rollup == .working)
        #expect(AttentionCounts([parent]).working == 1)
        let unhealthy = KeepAwakePolicy.evaluate(KeepAwakeInputs(threads: [parent], health: .unavailable(error: "x"), battery: nil,
            hold: .automatic, settings: KeepAwakeSettings(), now: t0, memory: KeepAwakeMemory()))
        #expect(unhealthy.reason == .unknownRetry(until: t0.addingTimeInterval(KeepAwakeSettings().unknownRetry)))
    }
}

private extension Optional where Wrapped == Bool {
    var isTrue: Bool { self == true }
}

// MARK: - Recent read window (CPU spin, 2026-12-10)

@Suite("T3 statev2 recent read window")
struct StateV2RecentWindowTests {
    static func lineage(_ parent: String) -> String {
        #"{"lineage":{"parentThreadId":"\#(parent)","relationshipToParent":"subagent"}}"#
    }

    @Test("Only threads updated within the window or with a live signal are read, with their ancestors")
    func recentOrLiveWithAncestors() throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.addSubagents([("sub-parent", "sub-child", "running"), ("done-parent", "done-child", "completed")])
        try fixture.execute("""
        ALTER TABLE orchestration_v2_projection_provider_threads ADD COLUMN payload_json TEXT NOT NULL DEFAULT '{}';
        INSERT INTO orchestration_v2_projection_threads (thread_id, title, updated_at, deleted_at, payload_json) VALUES
          ('recent-idle', 'Recent idle', '2026-10-25T08:00:00.000Z', NULL, '{}'),
          ('old-idle', 'Old idle', '2026-10-01T08:00:00.000Z', NULL, '{}'),
          ('recent-deleted', 'Recent deleted', '2026-10-25T08:00:00.000Z', '2026-10-25T09:00:00.000Z', '{}'),
          ('old-running', 'Old running', '2026-10-01T08:00:00.000Z', NULL, '{}'),
          ('old-approval', 'Old approval', '2026-10-01T08:00:00.000Z', NULL, '{}'),
          ('old-plan', 'Old plan', '2026-10-01T08:00:00.000Z', NULL, '{}'),
          ('old-unknown', 'Old unknown', '2026-10-01T08:00:00.000Z', NULL, '{}'),
          ('grandparent', 'Snoozed grandparent', '2026-10-01T08:00:00.000Z', NULL,
           '{"snoozedUntil":"2026-11-30T00:00:00.000Z"}'),
          ('mid', 'Mid', '2026-10-01T08:00:00.000Z', NULL, '\(Self.lineage("grandparent"))'),
          ('leaf', 'Leaf', '2026-10-01T08:00:00.000Z', NULL, '\(Self.lineage("mid"))'),
          ('old-kid', 'Old finished kid', '2026-10-01T08:00:00.000Z', NULL, '\(Self.lineage("old-running"))'),
          ('sub-parent', 'Sub parent', '2026-10-01T08:00:00.000Z', NULL, '{}'),
          ('sub-child', 'Sub child', '2026-10-01T08:00:00.000Z', NULL, '{}'),
          ('done-parent', 'Done parent', '2026-10-01T08:00:00.000Z', NULL, '{}'),
          ('done-child', 'Done child', '2026-10-01T08:00:00.000Z', NULL, '{}'),
          ('bg', 'Background', '2026-10-01T08:00:00.000Z', NULL, '{}');
        INSERT INTO orchestration_v2_projection_provider_sessions VALUES ('session', 'old-running', 'ready');
        INSERT INTO orchestration_v2_projection_provider_threads (provider_thread_id, thread_id, provider_session_id, status, payload_json) VALUES
          ('p-run', 'old-running', 'session', 'active', '{}'),
          ('p-leaf', 'leaf', 'session', 'active', '{}'),
          ('p-bg', 'bg', 'session', 'idle', '{"pendingBackgroundTasks":[{"taskId":"t","kind":"command"}]}');
        INSERT INTO orchestration_v2_projection_provider_turns VALUES
          ('turn-run', 'old-running', 'p-run', 1, 'running', '2026-10-01T08:00:00.000Z', NULL),
          ('turn-leaf', 'leaf', 'p-leaf', 1, 'running', '2026-10-01T08:00:00.000Z', NULL),
          ('turn-unknown', 'old-unknown', 'p-unknown', 1, 'future', NULL, NULL);
        INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('r', 'old-approval', 'command', 'pending', NULL);
        INSERT INTO orchestration_v2_projection_plans VALUES ('plan', 'old-plan', 'proposed_plan', 'active');
        """)
        let now = try Date("2026-10-25T12:00:00Z", strategy: .iso8601)
        let reader = T3Database(databasePath: fixture.path, recentWindow: 24 * 60 * 60, now: { now })
        defer { reader.close() }
        let ids = Set(try reader.fetchThreads().map(\.threadId))
        #expect(ids == ["recent-idle", "old-running", "old-approval", "old-plan", "old-unknown",
                        "grandparent", "mid", "leaf", "sub-parent", "sub-child", "bg"])

        // The snoozed ancestor still closes its running descendant.
        let summaries = try reader.fetchThreads().map {
            StateDeriver.deriveSummary(from: $0, now: now, existingSummary: nil, hadReadGap: false)
        }
        #expect(!StateDeriver.openThreads(summaries).contains { $0.threadId == "leaf" })

        let everything = T3Database(databasePath: fixture.path)
        defer { everything.close() }
        #expect(try everything.fetchThreads().count == 15)
    }

    @Test("The window also applies without the subagents table or background roster, and through a parent cycle")
    func recentWindowOnMinimalSchema() throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.seedWorkingChild()
        try fixture.execute("""
        INSERT INTO orchestration_v2_projection_threads (thread_id, title, payload_json) VALUES
          ('idle', 'Idle', '{}'), ('kid', 'Kid', '\(Self.lineage("idle"))'),
          ('loop-a', 'Loop A', '\(Self.lineage("loop-b"))'), ('loop-b', 'Loop B', '\(Self.lineage("loop-a"))');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('provider-loop', 'loop-a', 'session', 'active');
        INSERT INTO orchestration_v2_projection_provider_turns
          VALUES ('turn-loop', 'loop-a', 'provider-loop', 1, 'running', '2026-10-23T10:00:00Z', NULL);
        UPDATE orchestration_v2_projection_threads SET payload_json = '\(Self.lineage("parent"))' WHERE thread_id = 'parent:child';
        """)
        let now = try Date("2026-10-30T12:00:00Z", strategy: .iso8601)
        let reader = T3Database(databasePath: fixture.path, recentWindow: 24 * 60 * 60, now: { now })
        defer { reader.close() }
        // A parent cycle terminates and keeps both members.
        #expect(Set(try reader.fetchThreads().map(\.threadId)) == ["parent", "parent:child", "loop-a", "loop-b"])
    }

    @Test("A CLI fresh read sees a change before the next timer poll; stopped or stopping never hangs")
    @MainActor func refreshThreadsReadsNow() async throws {
        let fixture = try StateV2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = ThreadStore(database: T3Database(databasePath: fixture.path),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }),
            releaseSleep: ReleaseSleepController(operations: FakeReleaseSleep.inert))
        await store.refreshThreads()
        #expect(!store.health.isHealthy)

        store.pollInterval = 60
        store.start()
        defer { store.stop() }
        // start() already has a read in flight; the fresh read is the one after it.
        await store.refreshThreads()
        #expect(store.health.isHealthy && store.threads.isEmpty)
        try fixture.execute("INSERT INTO orchestration_v2_projection_threads (thread_id, title) VALUES ('new', 'New');")
        async let first: Void = store.refreshThreads()
        async let second: Void = store.refreshThreads()
        _ = await (first, second)
        #expect(store.threads.map(\.threadId) == ["new"])

        let pending = Task { await store.refreshThreads() }
        await Task.yield()
        store.stop()
        await pending.value
    }
}
