import Foundation
import SQLite3
import Testing
@testable import Vigil

/// A WAL database written by a long-lived `sqlite3` process, as T3 writes from its own.
private final class ExternalWriter {
    let directory: URL
    let path: String
    private let process = Process()
    private let input = Pipe()

    init(journal: String = "WAL") throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent("state.sqlite").path
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-bail", path]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        try execute("""
            PRAGMA journal_mode = \(journal);
            PRAGMA wal_autocheckpoint = 0;
            \(Self.schema)
            """)
    }

    deinit {
        try? quit()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Returns once the writer has run `sql`; the connection stays open.
    func execute(_ sql: String) throws {
        let done = directory.appendingPathComponent(UUID().uuidString).path
        try input.fileHandleForWriting.write(contentsOf: Data("\(sql)\n.system touch '\(done)'\n".utf8))
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: done) {
            try #require(process.isRunning && Date() < deadline, "sqlite3 writer failed: \(sql)")
            usleep(2_000)
        }
    }

    func insert(_ id: String) throws {
        try execute("INSERT INTO projection_threads (thread_id, title) VALUES ('\(id)', '\(id)');")
    }

    func quit() throws {
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
    }

    var walSize: Int {
        (try? FileManager.default.attributesOfItem(atPath: path + "-wal")[.size] as? Int) ?? 0
    }

    static let schema = """
        CREATE TABLE projection_projects (project_id TEXT, title TEXT);
        CREATE TABLE projection_threads (
          thread_id TEXT PRIMARY KEY, title TEXT, project_id TEXT, updated_at TEXT,
          snoozed_until TEXT, deleted_at TEXT, archived_at TEXT,
          pending_approval_count INTEGER DEFAULT 0, pending_user_input_count INTEGER DEFAULT 0,
          has_actionable_proposed_plan INTEGER DEFAULT 0);
        CREATE TABLE projection_turns (thread_id TEXT, state TEXT, requested_at TEXT,
                                      started_at TEXT, completed_at TEXT);
        """
}

private final class TestClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

@Suite("T3 read reuse")
struct T3ReadReuseTests {
    private func ids(_ reader: T3Database) throws -> Set<String> {
        Set(try reader.fetchThreads().map(\.threadId))
    }

    @Test("An unchanged database is not queried again")
    func unchanged() throws {
        let writer = try ExternalWriter()
        try writer.insert("a")
        let reader = T3Database(databasePath: writer.path)
        defer { reader.close() }
        for _ in 0..<3 { #expect(try ids(reader) == ["a"]) }
        #expect(reader.queryCount == 1)
    }

    @Test("Every external commit is seen, including across WAL checkpoints")
    func externalCommits() throws {
        let writer = try ExternalWriter()
        let reader = T3Database(databasePath: writer.path)
        defer { reader.close() }
        #expect(try ids(reader) == [])

        try writer.insert("a")
        #expect(try ids(reader) == ["a"])

        // Committed and checkpointed before the reader looks again.
        try writer.insert("b")
        try writer.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        #expect(writer.walSize == 0)
        #expect(try ids(reader) == ["a", "b"])

        // The first commit into the restarted WAL.
        try writer.insert("c")
        #expect(try ids(reader) == ["a", "b", "c"])

        try writer.insert("d")
        try writer.execute("PRAGMA wal_checkpoint(RESTART);")
        try writer.insert("e")
        #expect(try ids(reader) == ["a", "b", "c", "d", "e"])

        // Same row count and size, only a value differs.
        try writer.execute("UPDATE projection_threads SET title = 'z' WHERE thread_id = 'a';")
        try writer.execute("PRAGMA wal_checkpoint(PASSIVE);")
        #expect(try reader.fetchThreads().first { $0.threadId == "a" }?.title == "z")

        let queries = reader.queryCount
        _ = try reader.fetchThreads()
        #expect(reader.queryCount == queries)
    }

    @Test("Commits are seen after the writer that was running quits and another starts")
    func writerRestart() throws {
        let writer = try ExternalWriter()
        try writer.insert("a")
        let reader = T3Database(databasePath: writer.path)
        defer { reader.close() }
        #expect(try ids(reader) == ["a"])
        try writer.quit()
        #expect(try ids(reader) == ["a"])

        let next = Process()
        next.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        next.arguments = [writer.path, "INSERT INTO projection_threads (thread_id, title) VALUES ('b', 'b'); PRAGMA wal_checkpoint(TRUNCATE);"]
        next.standardOutput = FileHandle.nullDevice
        try next.run()
        next.waitUntilExit()
        #expect(next.terminationStatus == 0)
        #expect(try ids(reader) == ["a", "b"])
    }

    @Test("A reopened connection queries again")
    func reopen() throws {
        let writer = try ExternalWriter()
        let reader = T3Database(databasePath: writer.path)
        defer { reader.close() }
        _ = try reader.fetchThreads()
        reader.close()
        _ = try reader.fetchThreads()
        #expect(reader.queryCount == 2)
    }

    @Test("A failed read discards the reused records")
    func failure() throws {
        let writer = try ExternalWriter(journal: "DELETE")
        try writer.insert("a")
        let reader = T3Database(databasePath: writer.path)
        defer { reader.close() }
        #expect(try ids(reader) == ["a"])
        try writer.execute("BEGIN EXCLUSIVE;")
        #expect(throws: T3DatabaseError.self) { try reader.fetchThreads() }
        try writer.execute("ROLLBACK;")
        #expect(try ids(reader) == ["a"])
        #expect(reader.queryCount == 2)
    }

    @Test("A file replaced at the same path is read on the next poll")
    func replacedFile() throws {
        let old = try ExternalWriter(journal: "DELETE")
        try old.insert("old")
        let new = try ExternalWriter(journal: "DELETE")
        try new.insert("new")
        let reader = T3Database(databasePath: old.path)
        defer { reader.close() }
        #expect(try ids(reader) == ["old"])
        try #require(rename(new.path, old.path) == 0)
        #expect(try ids(reader) == ["new"])
    }

    @Test("An unchanged database is queried again after 5 minutes, or if the clock goes back")
    func maximumAge() throws {
        let writer = try ExternalWriter()
        let clock = TestClock()
        let reader = T3Database(databasePath: writer.path, now: { clock.now })
        defer { reader.close() }
        let start = clock.now
        _ = try reader.fetchThreads()
        clock.now = start.addingTimeInterval(T3Database.maxReuseAge - 1)
        _ = try reader.fetchThreads()
        #expect(reader.queryCount == 1)
        clock.now = start.addingTimeInterval(T3Database.maxReuseAge)
        _ = try reader.fetchThreads()
        #expect(reader.queryCount == 2)
        clock.now = start
        _ = try reader.fetchThreads()
        #expect(reader.queryCount == 3)
    }
}
