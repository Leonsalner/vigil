import Foundation
import SQLite3
import Testing
@testable import Vigil

@Suite("Live Acceptance Verification")
struct LiveAcceptanceTests {
    @Test("Verify live T3 statev2 work through independent read-only SQL",
          .enabled(if: ProcessInfo.processInfo.environment["VIGIL_LIVE_STATEV2"] == "1"))
    func testLiveT3DatabaseRead() throws {
        let reader = T3Database()
        defer { reader.close() }
        try verifyWorkingSnapshot(reader: reader)
        try #require((reader.databasePath as NSString).lastPathComponent == "statev2.sqlite")
        #expect(reader.databasePath == T3Database.defaultDatabasePath())
    }

    func verifyWorkingSnapshot(reader: T3Database, betweenReads: () throws -> Void = {}) throws {
        _ = try reader.fetchThreads()
        let connection = try #require(Mirror(reflecting: reader).children.first { $0.label == "db" }?.value as? OpaquePointer)
        #expect(sqlite3_db_readonly(connection, "main") == 1)
        // Independent SQL must see the same snapshot even if T3 completes a turn between reads.
        try #require(sqlite3_exec(connection, "BEGIN;", nil, nil, nil) == SQLITE_OK)
        defer {
            if let connection = Mirror(reflecting: reader).children.first(where: { $0.label == "db" })?.value as? OpaquePointer {
                sqlite3_exec(connection, "ROLLBACK;", nil, nil, nil)
            }
        }
        let started = Date()
        let records = try reader.fetchThreads()
        let duration = Date().timeIntervalSince(started)
        let db = try #require(Mirror(reflecting: reader).children.first { $0.label == "db" }?.value as? OpaquePointer)
        try #require(sqlite3_get_autocommit(db) == 0)
        print("Live source: \(reader.databasePath)")
        print("Reader query duration: \(String(format: "%.6f", duration)) s; rows: \(records.count)")

        print("Reader EXPLAIN QUERY PLAN:")
        for row in try rows(in: db, sql: "EXPLAIN QUERY PLAN " + T3Database.stateV2QuerySQL) {
            print(row.joined(separator: " | "))
        }

        try betweenReads()
        let live = try rows(in: db, sql: """
            SELECT v.thread_id, v.status, pt.status, s.status,
                   pt.thread_id = v.thread_id AS same_thread,
                   EXISTS (SELECT 1 FROM orchestration_v2_projection_runtime_requests r
                           WHERE r.thread_id = v.thread_id AND r.status = 'pending' AND r.resolved_at IS NULL
                             AND r.kind IN ('command', 'file-read', 'file-change', 'mcp-elicitation', 'permission', 'user_input'))
                   OR EXISTS (SELECT 1 FROM orchestration_v2_projection_plans p
                              WHERE p.thread_id = v.thread_id AND p.kind = 'proposed_plan' AND p.status = 'active') AS waiting
            FROM orchestration_v2_projection_provider_turns v
            JOIN orchestration_v2_projection_threads t ON t.thread_id = v.thread_id
            LEFT JOIN orchestration_v2_projection_provider_threads pt ON pt.provider_thread_id = v.provider_thread_id
            LEFT JOIN orchestration_v2_projection_provider_sessions s ON s.provider_session_id = pt.provider_session_id
            WHERE v.status = 'running' AND t.archived_at IS NULL AND t.deleted_at IS NULL
            ORDER BY v.thread_id;
            """)
        if live.isEmpty {
            print("Positive live acceptance pending: no running turn in the independent snapshot.")
        }
        try #require(!live.isEmpty, "Positive live acceptance requires existing running T3 work")
        let summaries = records.map {
            StateDeriver.deriveSummary(from: $0, now: Date(), existingSummary: nil, hadReadGap: false)
        }
        var expectedConfirmed = Set<String>()
        for row in live {
            let id = row[0]
            let summary = try #require(summaries.first { $0.threadId == id })
            print("Live thread: \(id); raw turn=\(row[1]), provider-thread=\(row[2]), session=\(row[3]), same-thread=\(row[4]), waiting=\(row[5]); state=\(summary.state.displayTitle), runtimeStatus=\(summary.runtimeStatus ?? "null"), isConfirmedWorking=\(summary.isConfirmedWorking)")
            #expect(summary.hasRunning)
            if row[2] == "active", ["ready", "running"].contains(row[3]), row[4] == "1", row[5] == "0" {
                expectedConfirmed.insert(id)
                #expect(summary.state == .working)
                #expect(summary.runtimeStatus == "running")
                #expect(summary.isConfirmedWorking)
            }
        }
        try #require(!expectedConfirmed.isEmpty, "Positive live acceptance requires corroborated work without human waiting")
        #expect(Set(summaries.filter(\.isConfirmedWorking).map(\.threadId)) == expectedConfirmed)
        print("Confirmed working IDs: \(expectedConfirmed.sorted().joined(separator: ", "))")
    }

    private func rows(in db: OpaquePointer, sql: String) throws -> [[String]] {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            if let statement { sqlite3_finalize(statement) }
            throw T3DatabaseError.prepareFailed(code: result, message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(statement)).map { index in
                    sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "null"
                })
            case SQLITE_DONE: return rows
            case let code:
                throw T3DatabaseError.stepFailed(code: code, message: String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}
