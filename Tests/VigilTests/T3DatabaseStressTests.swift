import Foundation
import SQLite3
import Testing
@testable import Vigil

@Suite("T3 database stress fixtures")
struct T3DatabaseStressTests {
    private func fixture() throws -> (URL, OpaquePointer) {
        let directory = URL(fileURLWithPath: "/tmp/vigil-swarm-t3").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("state.sqlite")
        var db: OpaquePointer?
        try #require(sqlite3_open(path.path, &db) == SQLITE_OK)
        let writer = try #require(db)
        try #require(sqlite3_exec(writer, """
            CREATE TABLE projection_projects (project_id TEXT, title TEXT);
            CREATE TABLE projection_threads (
              thread_id TEXT PRIMARY KEY, title TEXT, project_id TEXT, updated_at TEXT,
              snoozed_until TEXT, deleted_at TEXT, archived_at TEXT,
              pending_approval_count INTEGER DEFAULT 0, pending_user_input_count INTEGER DEFAULT 0,
              has_actionable_proposed_plan INTEGER DEFAULT 0);
            CREATE TABLE projection_turns (thread_id TEXT, state TEXT, requested_at TEXT,
                                          started_at TEXT, completed_at TEXT);
            """, nil, nil, nil) == SQLITE_OK)
        return (directory, writer)
    }

    @Test("An exclusive writer lock fails as unknown and the next poll recovers")
    func lockedDatabase() throws {
        let (directory, writer) = try fixture()
        defer { sqlite3_close(writer); try? FileManager.default.removeItem(at: directory) }
        let reader = T3Database(databasePath: directory.appendingPathComponent("state.sqlite").path)
        defer { reader.close() }
        #expect(try reader.fetchThreads().isEmpty)
        try #require(sqlite3_exec(writer, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK)
        #expect(throws: T3DatabaseError.self) { try reader.fetchThreads() }
        try #require(sqlite3_exec(writer, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
        #expect(try reader.fetchThreads().isEmpty)
    }

    @Test("Ten thousand threads retain one row each despite duplicate running turns")
    func largeProjection() throws {
        let (directory, writer) = try fixture()
        defer { sqlite3_close(writer); try? FileManager.default.removeItem(at: directory) }
        try #require(sqlite3_exec(writer, """
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i + 1 FROM n WHERE i < 10000)
            INSERT INTO projection_threads(thread_id, title) SELECT 't' || i, 'Thread ' || i FROM n;
            INSERT INTO projection_turns(thread_id, state, started_at)
              SELECT thread_id, 'running', '2099-01-01T00:00:00Z' FROM projection_threads;
            INSERT INTO projection_turns SELECT * FROM projection_turns;
            """, nil, nil, nil) == SQLITE_OK)
        let reader = T3Database(databasePath: directory.appendingPathComponent("state.sqlite").path)
        defer { reader.close() }
        let records = try reader.fetchThreads()
        #expect(records.count == 10000)
        #expect(Set(records.map(\.threadId)).count == 10000)
        #expect(records.allSatisfy { $0.hasRunning })
        #expect(records.allSatisfy { $0.runningSinceString == "2099-01-01T00:00:00Z" })
    }
}
