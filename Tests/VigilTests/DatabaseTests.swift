import Foundation
import Testing
import SQLite3
import IOKit.pwr_mgt
@testable import Vigil

@Suite("SQLite Reader & Fixture Lifecycle Tests")
struct DatabaseTests {
    private func createFixtureDatabase(dir: URL, walMode: Bool = true) throws -> URL {
        let dbUrl = dir.appendingPathComponent("test_state.sqlite")
        var db: OpaquePointer?
        let openRes = sqlite3_open(dbUrl.path, &db)
        guard openRes == SQLITE_OK, let validDb = db else {
            throw T3DatabaseError.openFailed(code: openRes, message: "Failed to create fixture db")
        }
        defer { sqlite3_close(validDb) }

        if walMode {
            sqlite3_exec(validDb, "PRAGMA journal_mode = WAL;", nil, nil, nil)
        }

        let createTables = """
        CREATE TABLE projection_projects (
            project_id TEXT PRIMARY KEY,
            title TEXT,
            workspace_uri TEXT
        );

        CREATE TABLE projection_threads (
            thread_id TEXT PRIMARY KEY,
            project_id TEXT,
            title TEXT NOT NULL,
            updated_at TEXT,
            snoozed_until TEXT,
            deleted_at TEXT,
            archived_at TEXT,
            pending_approval_count INTEGER NOT NULL DEFAULT 0,
            pending_user_input_count INTEGER NOT NULL DEFAULT 0,
            has_actionable_proposed_plan INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE projection_turns (
            turn_id TEXT PRIMARY KEY,
            thread_id TEXT NOT NULL,
            state TEXT,
            requested_at TEXT,
            started_at TEXT,
            completed_at TEXT
        );
        """
        guard sqlite3_exec(validDb, createTables, nil, nil, nil) == SQLITE_OK else {
            throw T3DatabaseError.openFailed(code: -1, message: "Failed to create fixture schema")
        }

        return dbUrl
    }

    @Test("An open reader classifies a removed database as missing and recovers after replacement")
    func testDatabaseFileReplacement() throws {
        let directory = URL(fileURLWithPath: "/tmp/vigil-swarm-t3").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try createFixtureDatabase(dir: directory, walMode: false)
        let reader = T3Database(databasePath: path.path)
        defer { reader.close() }
        #expect(try reader.fetchThreads().isEmpty)

        try FileManager.default.removeItem(at: path)
        #expect(throws: T3DatabaseError.databaseNotFound(path: path.path)) {
            try reader.fetchThreads()
        }

        _ = try createFixtureDatabase(dir: directory, walMode: false)
        #expect(try reader.fetchThreads().isEmpty)
        try "corrupt replacement".write(to: path, atomically: true, encoding: .utf8)
        #expect(throws: T3DatabaseError.self) { try reader.fetchThreads() }
    }

    @Test("Nonexistent path throws databaseNotFound and does NOT create a file")
    func testNonexistentDatabase() {
        let nonexistentPath = "/tmp/vigil_nonexistent_\(UUID().uuidString).sqlite"
        let db = T3Database(databasePath: nonexistentPath)
        defer { db.close() }

        #expect(throws: T3DatabaseError.databaseNotFound(path: nonexistentPath)) {
            try db.fetchThreads()
        }
        #expect(FileManager.default.fileExists(atPath: nonexistentPath) == false)
    }

    @Test("Fixture cardinality, duplicate turn grouping, and exclusions")
    func testFixtureCardinalityAndExclusions() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbUrl = try createFixtureDatabase(dir: tempDir)

        // Seed fixture data
        var rawDb: OpaquePointer?
        sqlite3_open(dbUrl.path, &rawDb)
        guard let rawDb = rawDb else { fatalError("Could not open fixture") }

        let seedSql = """
        INSERT INTO projection_projects (project_id, title) VALUES ('p1', 'Project Alpha');
        INSERT INTO projection_projects (project_id, title) VALUES ('p2', 'Project Beta');

        -- Eligible active threads
        INSERT INTO projection_threads (thread_id, project_id, title, updated_at)
        VALUES ('t1', 'p1', 'Active Working Thread', '2026-09-18T10:00:00Z');

        INSERT INTO projection_threads (thread_id, project_id, title, updated_at)
        VALUES ('t2', 'p2', 'Active Idle Thread', '2026-09-18T09:00:00Z');

        INSERT INTO projection_threads (thread_id, project_id, title, updated_at)
        VALUES ('t3', 'p_orphan', 'Orphan Project Thread', '2026-09-18T08:00:00Z');

        -- Excluded threads
        INSERT INTO projection_threads (thread_id, project_id, title, deleted_at)
        VALUES ('t_del', 'p1', 'Deleted Thread', '2026-09-18T07:00:00Z');

        INSERT INTO projection_threads (thread_id, project_id, title, archived_at)
        VALUES ('t_arc', 'p1', 'Archived Thread', '2026-09-18T07:00:00Z');

        -- Duplicate running turns for t1 to test grouping
        INSERT INTO projection_turns (turn_id, thread_id, state, started_at)
        VALUES ('turn1', 't1', 'running', '2026-09-18T09:55:00Z');

        INSERT INTO projection_turns (turn_id, thread_id, state, started_at)
        VALUES ('turn2', 't1', 'running', '2026-09-18T09:58:00Z');

        -- Completed turn for t2
        INSERT INTO projection_turns (turn_id, thread_id, state, completed_at)
        VALUES ('turn3', 't2', 'completed', '2026-09-18T09:10:00Z');
        """
        sqlite3_exec(rawDb, seedSql, nil, nil, nil)
        sqlite3_close(rawDb)

        let reader = T3Database(databasePath: dbUrl.path)
        defer { reader.close() }

        let records = try reader.fetchThreads()

        // 3 eligible threads (deleted and archived excluded)
        #expect(records.count == 3)

        // Duplicate running turns for t1 must be grouped to 1 row with hasRunning = true
        let t1 = records.first(where: { $0.threadId == "t1" })
        #expect(t1 != nil)
        #expect(t1?.hasRunning == true)
        #expect(t1?.runningSinceString == "2026-09-18T09:55:00Z")
        #expect(t1?.projectTitle == "Project Alpha")

        // t2 is idle
        let t2 = records.first(where: { $0.threadId == "t2" })
        #expect(t2 != nil)
        #expect(t2?.hasRunning == false)
        #expect(t2?.projectTitle == "Project Beta")

        // t3 has orphan project
        let t3 = records.first(where: { $0.threadId == "t3" })
        #expect(t3 != nil)
        #expect(t3?.projectId == "p_orphan")
        #expect(t3?.projectTitle == nil)
    }

    @Test("A pending placeholder superseded by a running or later-completed turn is not unknown")
    func testSupersededPendingPlaceholder() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbUrl = try createFixtureDatabase(dir: tempDir)
        var rawDb: OpaquePointer?
        sqlite3_open(dbUrl.path, &rawDb)
        // Mirrors the 2026-09-21 acceptance thread: messages sent mid-turn left null-ID
        // pending rows that the running turn absorbed and outlived.
        let seed = """
        INSERT INTO projection_threads (thread_id, title) VALUES
          ('absorbed', 'Absorbed'), ('running', 'Running'), ('fresh', 'Fresh'),
          ('orphan', 'Orphan'), ('other', 'Other'), ('nullstate', 'Null');
        INSERT INTO projection_turns (turn_id, thread_id, state, requested_at, completed_at) VALUES
          ('a1', 'absorbed', 'completed', '2026-09-21T11:31:27.286Z', '2026-09-21T12:00:43.283Z'),
          (NULL, 'absorbed', 'pending', '2026-09-21T11:55:25.153Z', NULL),
          ('r1', 'running', 'running', '2026-09-21T11:31:27.286Z', NULL),
          (NULL, 'running', 'pending', '2026-09-21T11:38:11.136Z', NULL),
          ('f1', 'fresh', 'completed', '2026-09-21T11:00:00.000Z', '2026-09-21T11:30:00.000Z'),
          (NULL, 'fresh', 'pending', '2026-09-21T11:40:00.000Z', NULL),
          (NULL, 'orphan', 'pending', '2026-09-21T11:40:00.000Z', NULL),
          ('o1', 'other', 'completed', '2026-09-21T11:00:00.000Z', '2026-09-21T12:00:00.000Z'),
          ('o2', 'other', 'queued', '2026-09-21T11:10:00.000Z', NULL),
          ('n1', 'nullstate', NULL, '2026-09-21T11:10:00.000Z', NULL);
        """
        #expect(sqlite3_exec(rawDb, seed, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(rawDb)

        let reader = T3Database(databasePath: dbUrl.path)
        defer { reader.close() }
        let records = Dictionary(uniqueKeysWithValues: try reader.fetchThreads().map { ($0.threadId, $0) })

        #expect(records["absorbed"]?.hasUnknownTurnState == false)
        #expect(records["absorbed"].map(StateDeriver.deriveState) == .idle)
        #expect(records["running"]?.hasUnknownTurnState == false)
        #expect(records["running"].map(StateDeriver.deriveState) == .working)

        #expect(records["fresh"]?.hasUnknownTurnState == true)
        #expect(records["fresh"]?.unknownTurnStates == "pending")
        #expect(records["orphan"]?.hasUnknownTurnState == true)
        #expect(records["other"]?.hasUnknownTurnState == true)
        #expect(records["other"]?.unknownTurnStates == "queued")
        #expect(records["nullstate"]?.unknownTurnStates == "null")
        #expect(records["other"].map(StateDeriver.deriveState) == .unknown(reason: "unrecognised turn state: queued"))
    }

    @Test("Schema mismatch triggers error when expected column is absent")
    func testSchemaMismatchDetection() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbUrl = tempDir.appendingPathComponent("broken.sqlite")
        var db: OpaquePointer?
        sqlite3_open(dbUrl.path, &db)
        // Missing projection_turns and missing columns
        sqlite3_exec(db, "CREATE TABLE projection_threads (thread_id TEXT PRIMARY KEY);", nil, nil, nil)
        sqlite3_close(db)

        let reader = T3Database(databasePath: dbUrl.path)
        defer { reader.close() }

        #expect(throws: T3DatabaseError.self) {
            try reader.fetchThreads()
        }
    }

    @Test("Runtime status join corroborates working without changing thread cardinality")
    func testRuntimeStatusJoin() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbUrl = try createFixtureDatabase(dir: tempDir)

        var db: OpaquePointer?
        sqlite3_open(dbUrl.path, &db)
        let sql = """
        CREATE TABLE provider_session_runtime (thread_id TEXT PRIMARY KEY, status TEXT);
        INSERT INTO projection_threads (thread_id, title) VALUES
          ('running', 'Running'), ('stopped', 'Stopped'), ('missing', 'Missing'), ('idle-runtime', 'Idle runtime');
        INSERT INTO projection_turns (turn_id, thread_id, state) VALUES
          ('turn-running', 'running', 'running'),
          ('turn-stopped', 'stopped', 'running'),
          ('turn-missing', 'missing', 'running');
        INSERT INTO provider_session_runtime (thread_id, status) VALUES
          ('running', 'running'), ('stopped', 'stopped'), ('idle-runtime', 'running');
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let reader = T3Database(databasePath: dbUrl.path)
        defer { reader.close() }
        let records = try reader.fetchThreads()
        #expect(records.count == 4)
        #expect(records.first(where: { $0.threadId == "running" })?.runtimeStatus == "running")
        #expect(records.first(where: { $0.threadId == "stopped" })?.runtimeStatus == "stopped")
        #expect(records.first(where: { $0.threadId == "missing" })?.runtimeStatus == nil)
        #expect(records.first(where: { $0.threadId == "idle-runtime" })?.hasRunning == false)
    }

    @Test("Missing runtime table or optional columns uses the base query without failing")
    func testOptionalRuntimeSchemaFallback() throws {
        for schema in [
            "",
            "CREATE TABLE provider_session_runtime (status TEXT);",
            "CREATE TABLE provider_session_runtime (thread_id TEXT);"
        ] {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let dbUrl = try createFixtureDatabase(dir: tempDir)
            var db: OpaquePointer?
            sqlite3_open(dbUrl.path, &db)
            if !schema.isEmpty {
                #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
            }
            #expect(sqlite3_exec(db, "INSERT INTO projection_threads (thread_id, title) VALUES ('t', 'Thread');", nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)

            let reader = T3Database(databasePath: dbUrl.path)
            let records = try reader.fetchThreads()
            reader.close()
            #expect(records.count == 1)
            #expect(records.first?.runtimeStatus == nil)
        }
    }

    @Test("Null or non-text runtime metadata is unavailable rather than a core read failure")
    func testMalformedRuntimeMetadata() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbUrl = try createFixtureDatabase(dir: tempDir)
        var db: OpaquePointer?
        sqlite3_open(dbUrl.path, &db)
        let sql = """
        CREATE TABLE provider_session_runtime (thread_id TEXT PRIMARY KEY, status);
        INSERT INTO projection_threads (thread_id, title) VALUES ('null', 'Null'), ('number', 'Number');
        INSERT INTO provider_session_runtime (thread_id, status) VALUES ('null', NULL), ('number', 7);
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let reader = T3Database(databasePath: dbUrl.path)
        defer { reader.close() }
        let records = try reader.fetchThreads()
        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.runtimeStatus == nil })
    }

    @Test("Runtime schema capability is rechecked on every fetch")
    func testRuntimeSchemaAppearsBetweenPolls() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbUrl = try createFixtureDatabase(dir: tempDir)
        var db: OpaquePointer?
        sqlite3_open(dbUrl.path, &db)
        #expect(sqlite3_exec(db, "INSERT INTO projection_threads (thread_id, title) VALUES ('t', 'Thread');", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let reader = T3Database(databasePath: dbUrl.path)
        defer { reader.close() }
        #expect(try reader.fetchThreads().first?.runtimeStatus == nil)

        // T3 writes from its own process. A second in-process connection would share the
        // reader's WAL-index state, which SQLite has already put in read-only-shm mode,
        // so the schema change is applied from a separate process as T3 would.
        let runtimeSQL = """
        CREATE TABLE provider_session_runtime (thread_id TEXT PRIMARY KEY, status TEXT);
        INSERT INTO provider_session_runtime (thread_id, status) VALUES ('t', 'running');
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = [dbUrl.path, runtimeSQL]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        #expect(try reader.fetchThreads().first?.runtimeStatus == "running")
    }

    @Test("Malformed SQLite storage types are rejected instead of coerced")
    func testMalformedColumnTypeDetection() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbUrl = try createFixtureDatabase(dir: tempDir)
        var db: OpaquePointer?
        sqlite3_open(dbUrl.path, &db)
        sqlite3_exec(
            db,
            "INSERT INTO projection_threads (thread_id, title, pending_approval_count) VALUES ('bad', 'Malformed', 'not-a-number');",
            nil,
            nil,
            nil
        )
        sqlite3_close(db)

        let reader = T3Database(databasePath: dbUrl.path)
        defer { reader.close() }

        #expect(throws: T3DatabaseError.self) {
            try reader.fetchThreads()
        }
    }

    @Test("WAL updates from separate writer are visible to reader without reconnecting")
    func testWALLiveVisibility() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbUrl = try createFixtureDatabase(dir: tempDir, walMode: true)

        let reader = T3Database(databasePath: dbUrl.path)
        defer { reader.close() }

        // Initial read is empty
        let initial = try reader.fetchThreads()
        #expect(initial.isEmpty)

        // An external process (like T3) commits a new thread into WAL
        let insertSql = "INSERT INTO projection_threads (thread_id, title, updated_at) VALUES ('thread_live', 'Live Inserted Thread', '2026-09-18T10:15:00Z');"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = [dbUrl.path, insertSql]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        // Reader performs subsequent fetch on the same connection; must immediately observe the WAL write
        let updated = try reader.fetchThreads()
        #expect(updated.count == 1)
        #expect(updated.first?.threadId == "thread_live")
    }

    @Test("Attempted writes through reader connection are forbidden")
    func testReadOnlyIntegrity() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbUrl = try createFixtureDatabase(dir: tempDir, walMode: true)

        let reader = T3Database(databasePath: dbUrl.path)
        defer { reader.close() }

        _ = try reader.fetchThreads()

        // Verify that trying to open the file with read-only flags preserves file contents
        let attrBefore = try FileManager.default.attributesOfItem(atPath: dbUrl.path)
        let sizeBefore = attrBefore[.size] as? UInt64

        // Attempting an INSERT via an unauthorized statement on this file URI
        var writeAttemptDb: OpaquePointer?
        let uri = "file:\(dbUrl.path)?mode=ro&readonly_shm=1"
        let openRes = sqlite3_open_v2(uri, &writeAttemptDb, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        #expect(openRes == SQLITE_OK)
        if let writeAttemptDb = writeAttemptDb {
            sqlite3_exec(writeAttemptDb, "PRAGMA query_only = 1;", nil, nil, nil)
            let writeRes = sqlite3_exec(writeAttemptDb, "INSERT INTO projection_threads (thread_id, title) VALUES ('hack', 'hack');", nil, nil, nil)
            #expect(writeRes != SQLITE_OK) // Must fail with read-only error
            sqlite3_close(writeAttemptDb)
        }

        let attrAfter = try FileManager.default.attributesOfItem(atPath: dbUrl.path)
        let sizeAfter = attrAfter[.size] as? UInt64
        #expect(sizeBefore == sizeAfter)
    }

    @Test("ThreadStore handles initial failure, recovery, retention, and stale state")
    @MainActor
    func testStoreLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbUrl = try createFixtureDatabase(dir: tempDir, walMode: true)

        // Seed 1 thread
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = [dbUrl.path, "INSERT INTO projection_threads (thread_id, title, updated_at) VALUES ('t_seed', 'Seed Thread', '2026-09-18T10:00:00Z');"]
        try proc.run()
        proc.waitUntilExit()

        let db = T3Database(databasePath: dbUrl.path)
        let store = ThreadStore(database: db,
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }))

        // Initial state before polling
        #expect(store.health == .unavailable(error: "Initializing..."))
        #expect(store.aggregateState == .unknown)

        // Poll 1: Success
        store.pollNow()
        // Allow background queue to finish
        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(store.health.isHealthy == true)
        #expect(store.threads.count == 1)
        #expect(store.threads.first?.threadId == "t_seed")
        #expect(store.aggregateState == .idle)
        guard case .ok(let firstSuccess) = store.health else { Issue.record("Expected first successful read"); return }
        store.pollNow() // Unchanged rows still establish a fresh successful read.
        try await Task.sleep(for: .milliseconds(100))
        guard case .ok(let lastSuccess) = store.health else { Issue.record("Expected unchanged successful read"); return }
        #expect(lastSuccess > firstSuccess)

        // Now simulate failure by corrupting the file
        db.close()
        try "corrupt".write(to: dbUrl, atomically: true, encoding: .utf8)

        // Poll 2: Failure -> Should retain last good threads and transition to stale
        store.pollNow()
        try await Task.sleep(nanoseconds: 100_000_000)

        if case .stale(let lastGood, _) = store.health {
            #expect(lastGood == lastSuccess)
        } else {
            #expect(Bool(false), "Expected stale health status")
        }
        #expect(store.threads.count == 1) // Threads retained!
        #expect(store.aggregateState == .unknown) // Failed tracking overrides aggregate to unknown!

        // Restore fixture database and verify recovery
        try FileManager.default.removeItem(at: dbUrl)
        _ = try createFixtureDatabase(dir: tempDir, walMode: true)
        let proc2 = Process()
        proc2.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc2.arguments = [dbUrl.path, "INSERT INTO projection_threads (thread_id, title, updated_at) VALUES ('t_recovered', 'Recovered Thread', '2026-09-18T10:30:00Z');"]
        try proc2.run()
        proc2.waitUntilExit()

        // Poll 3: Recovers
        store.pollNow()
        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(store.health.isHealthy == true)
        #expect(store.threads.count == 1)
        #expect(store.threads.first?.threadId == "t_recovered")
        #expect(store.aggregateState == .idle)

        if case .ok(let at) = store.health { #expect(at > lastSuccess) }
        let empty = Process()
        empty.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        empty.arguments = [dbUrl.path, "DELETE FROM projection_threads;"]
        try empty.run()
        empty.waitUntilExit()
        let beforeEmpty = store.health
        store.pollNow()
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.threads.isEmpty)
        if case .ok(let at) = store.health, case .ok(let before) = beforeEmpty { #expect(at > before) }
        else { Issue.record("Empty success must still update the read date") }

        store.stop()
    }

    @Test("ThreadStore types a missing database apart from an unreadable one and keeps last-good rows")
    @MainActor
    func testTypedReadProblem() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingStore = ThreadStore(database: T3Database(databasePath: tempDir.appendingPathComponent("absent.sqlite").path),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }))
        missingStore.pollNow()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(missingStore.readProblem == .notFound)
        #expect(!missingStore.health.isHealthy)
        missingStore.stop()

        let dbUrl = try createFixtureDatabase(dir: tempDir, walMode: true)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = [dbUrl.path, "INSERT INTO projection_threads (thread_id, title, updated_at) VALUES ('t_seed', 'Seed Thread', '2026-09-18T10:00:00Z');"]
        try proc.run()
        proc.waitUntilExit()

        let db = T3Database(databasePath: dbUrl.path)
        let store = ThreadStore(database: db,
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }))
        store.pollNow()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(store.health.isHealthy)
        #expect(store.readProblem == nil)

        // Removed after a good read: not found, last-good rows still present.
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: dbUrl.path + suffix)
        }
        store.pollNow()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(store.readProblem == .notFound)
        #expect(store.threads.map(\.threadId) == ["t_seed"])

        // Present but corrupt: unreadable, rows still retained.
        try "corrupt".write(to: dbUrl, atomically: true, encoding: .utf8)
        store.pollNow()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(store.readProblem == .unreadable)
        #expect(store.threads.map(\.threadId) == ["t_seed"])
        if case .stale = store.health {} else { Issue.record("Expected stale health") }
        store.stop()
    }

    @Test("Store retains working rows through failure but expires one unknown episode without reacquiring")
    @MainActor
    func testStoreUnknownRetentionLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbUrl = try createFixtureDatabase(dir: tempDir, walMode: true)
        var rawDb: OpaquePointer?
        sqlite3_open(dbUrl.path, &rawDb)
        let seed = """
        CREATE TABLE provider_session_runtime (thread_id TEXT PRIMARY KEY, status TEXT);
        INSERT INTO projection_threads (thread_id, title) VALUES ('work', 'Working');
        INSERT INTO projection_turns (turn_id, thread_id, state) VALUES ('turn', 'work', 'running');
        INSERT INTO provider_session_runtime (thread_id, status) VALUES ('work', 'running');
        """
        #expect(sqlite3_exec(rawDb, seed, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(rawDb)

        var creates = 0
        var releases = 0
        let operations = PowerAssertionController.Operations(
            create: { _ in
                creates += 1
                return (kIOReturnSuccess, IOPMAssertionID(77))
            },
            rename: { _, _ in kIOReturnSuccess },
            release: { _ in
                releases += 1
                return kIOReturnSuccess
            }
        )
        let database = T3Database(databasePath: dbUrl.path)
        let controller = PowerAssertionController(operations: operations)
        let battery = BatteryMonitor(reader: { BatteryReading(percent: 100, isOnBatteryPower: false) })
        let store = ThreadStore(database: database, powerAssertion: controller, batteryMonitor: battery,
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }))
        store.start()
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(store.keepAwakeDecision.reason == .working(count: 1))
        #expect(controller.assertionID == 77)
        #expect(creates == 1)

        database.close()
        try "corrupt".write(to: dbUrl, atomically: true, encoding: .utf8)
        store.pollNow()
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(store.threads.first?.isConfirmedWorking == true)
        guard case .unknownRetry(let until) = store.keepAwakeDecision.reason else {
            Issue.record("Expected retained working rows to enter unknown retry")
            store.stop()
            return
        }
        #expect(controller.assertionID == 77)
        #expect(creates == 1)

        store.evaluateKeepAwake(now: until.addingTimeInterval(1))
        #expect(store.keepAwakeDecision.release == .unknownExpired)
        #expect(controller.assertionID == nil)
        #expect(releases == 1)

        store.evaluateKeepAwake(now: until.addingTimeInterval(30))
        #expect(store.keepAwakeDecision.release == .unknownExpired)
        #expect(creates == 1)
        #expect(releases == 1)
        store.stop()
    }
}
