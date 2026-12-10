import Foundation
import SQLite3

public enum T3DatabaseError: Error, LocalizedError, Equatable {
    case databaseNotFound(path: String)
    case openFailed(code: Int32, message: String)
    case notReadOnly
    case pragmaFailed(message: String)
    case prepareFailed(code: Int32, message: String)
    case schemaMismatch(missingColumn: String)
    case stepFailed(code: Int32, message: String)
    case decodeFailed(reason: String)

    public var errorDescription: String? {
        switch self {
        case .databaseNotFound(let path):
            return "Database file not found at \(path)"
        case .openFailed(let code, let message):
            return "Failed to open SQLite database (code \(code)): \(message)"
        case .notReadOnly:
            return "SQLite connection is not read-only"
        case .pragmaFailed(let message):
            return "Failed to set PRAGMA query_only: \(message)"
        case .prepareFailed(let code, let message):
            return "Failed to prepare query (code \(code)): \(message)"
        case .schemaMismatch(let missingColumn):
            return "Schema mismatch: required column '\(missingColumn)' not found"
        case .stepFailed(let code, let message):
            return "Failed during query step (code \(code)): \(message)"
        case .decodeFailed(let reason):
            return "Failed to decode row: \(reason)"
        }
    }
}

public final class T3Database: @unchecked Sendable {
    public private(set) var databasePath: String
    private let userdataDirectory: String?
    private var db: OpaquePointer?
    private var openedFile: FileID?
    /// The last successful read on this connection, reused while `data_version` is unchanged.
    private var lastRead: (records: [RawThreadRecord], dataVersion: Int64, at: Date)?
    /// Re-query this often regardless, so threads age out of the recent window.
    static let maxReuseAge: TimeInterval = 5 * 60
    private(set) var queryCount = 0

    private struct FileID: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private static let queryPrefix = """
    WITH turn_bounds AS (
      SELECT thread_id,
             MAX(CASE WHEN state = 'running' THEN 1 ELSE 0 END) AS has_running,
             MAX(CASE WHEN state IN ('completed', 'error', 'interrupted')
                      THEN completed_at END) AS last_completed_at
      FROM projection_turns
      GROUP BY thread_id
    ),
    classified_turns AS (
      -- A `pending` placeholder is superseded (SPEC.md N4) when its thread has a running
      -- turn, or a turn that finished after the placeholder was requested.
      SELECT pt.thread_id, pt.state, pt.requested_at, pt.started_at,
             CASE WHEN pt.state IS NOT NULL AND
                       pt.state IN ('running', 'completed', 'error', 'interrupted') THEN 0
                  WHEN pt.state = 'pending' AND
                       (b.has_running = 1 OR
                        (pt.requested_at IS NOT NULL AND b.last_completed_at > pt.requested_at)) THEN 0
                  ELSE 1 END AS is_unknown
      FROM projection_turns AS pt
      JOIN turn_bounds AS b ON b.thread_id = pt.thread_id
    ),
    turn_summary AS (
      SELECT thread_id,
             MAX(CASE WHEN state = 'running' THEN 1 ELSE 0 END) AS has_running,
             MIN(CASE WHEN state = 'running'
                      THEN COALESCE(started_at, requested_at) END) AS running_since,
             MAX(is_unknown) AS has_unknown_turn_state,
             GROUP_CONCAT(DISTINCT CASE WHEN is_unknown = 1
                                        THEN COALESCE(state, 'null') END) AS unknown_turn_states
      FROM classified_turns
      GROUP BY thread_id
    )
    """

    private static let selectPrefix = """
    SELECT t.thread_id, t.title, t.project_id, p.title AS project_title,
           t.updated_at, t.snoozed_until,
           t.pending_approval_count, t.pending_user_input_count,
           t.has_actionable_proposed_plan,
           COALESCE(r.has_running, 0) AS has_running,
           r.running_since,
           COALESCE(r.has_unknown_turn_state, 0) AS has_unknown_turn_state,
           r.unknown_turn_states,
           NULL AS parent_thread_id, 0 AS running_subagent_count, 0 AS subagent_running,
    """

    public static let querySQL = queryPrefix + selectPrefix + """
           rt.status AS runtime_status
    FROM projection_threads AS t
    LEFT JOIN turn_summary AS r ON r.thread_id = t.thread_id
    LEFT JOIN projection_projects AS p ON p.project_id = t.project_id
    LEFT JOIN provider_session_runtime AS rt ON rt.thread_id = t.thread_id
    WHERE t.deleted_at IS NULL AND t.archived_at IS NULL
    ORDER BY t.updated_at DESC, t.thread_id;
    """

    public static let baseQuerySQL = queryPrefix + selectPrefix + """
           NULL AS runtime_status
    FROM projection_threads AS t
    LEFT JOIN turn_summary AS r ON r.thread_id = t.thread_id
    LEFT JOIN projection_projects AS p ON p.project_id = t.project_id
    WHERE t.deleted_at IS NULL AND t.archived_at IS NULL
    ORDER BY t.updated_at DESC, t.thread_id;
    """

    static let stateV2QuerySQL = stateV2Query(subagents: true, roster: true, projectRoot: true)

    /// The background roster entries (B13) of this thread's live provider threads, as a JSON array of
    /// `{taskId, kind, awaited}`. A malformed payload or roster yields no entries. An idle provider
    /// thread still counts: background work outlives its turn, and T3 treats a non-empty roster as live.
    private static let backgroundTasksColumn = """
    (SELECT json_group_array(json_object(
                'taskId', json_extract(e.value, '$.taskId'),
                'kind', json_extract(e.value, '$.kind'),
                'awaited', json_type(e.value, '$.awaited') = 'true'))
            FROM orchestration_v2_projection_provider_threads AS pt
            JOIN orchestration_v2_projection_provider_sessions AS s
              ON s.provider_session_id = pt.provider_session_id
            JOIN json_each(CASE WHEN json_valid(pt.payload_json) THEN
                             CASE WHEN json_type(pt.payload_json, '$.pendingBackgroundTasks') = 'array'
                                  THEN pt.payload_json END END,
                           '$.pendingBackgroundTasks') AS e
            WHERE pt.thread_id = t.thread_id
              AND s.status IN ('ready', 'running') AND e.type = 'object') AS background_tasks,
    """

    /// Lineage from the thread payload; the subagents table adds a fallback parent and running agents.
    /// `recentOnly` reads threads updated since the bound cutoff (`?1`) or with any live signal, plus
    /// their ancestors; older idle threads change nothing Vigil shows or holds for.
    static func stateV2Query(subagents: Bool, roster: Bool = false, projectRoot: Bool = false,
                             recentOnly: Bool = false) -> String {
        let lineage = """
        CASE WHEN json_valid(t.payload_json)
               AND json_extract(t.payload_json, '$.lineage.relationshipToParent') = 'subagent'
             THEN json_extract(t.payload_json, '$.lineage.parentThreadId') END
        """
        let parent = subagents ? """
        COALESCE(\(lineage), (SELECT s.thread_id FROM orchestration_v2_projection_subagents AS s
                               WHERE s.child_thread_id = t.thread_id LIMIT 1))
        """ : lineage
        let liveSubagents = subagents ? """
          UNION SELECT thread_id FROM orchestration_v2_projection_subagents
                WHERE status IN ('pending', 'running', 'waiting')
          UNION SELECT child_thread_id FROM orchestration_v2_projection_subagents
                WHERE status IN ('pending', 'running', 'waiting')
        """ : ""
        let liveRoster = roster ? """
          UNION SELECT pt.thread_id FROM orchestration_v2_projection_provider_threads AS pt
                JOIN orchestration_v2_projection_provider_sessions AS s
                  ON s.provider_session_id = pt.provider_session_id
                WHERE s.status IN ('ready', 'running') AND json_valid(pt.payload_json)
                  AND json_type(pt.payload_json, '$.pendingBackgroundTasks') = 'array'
                  AND json_array_length(pt.payload_json, '$.pendingBackgroundTasks') > 0
        """ : ""
        let recentCTEs = recentOnly ? """
        , active AS (
          SELECT thread_id FROM orchestration_v2_projection_threads
          WHERE deleted_at IS NULL AND archived_at IS NULL AND julianday(updated_at) >= julianday(?1)
          UNION SELECT thread_id FROM orchestration_v2_projection_provider_turns WHERE status = 'running'
          UNION SELECT thread_id FROM orchestration_v2_projection_runtime_requests
                WHERE status = 'pending' AND resolved_at IS NULL
          UNION SELECT thread_id FROM orchestration_v2_projection_plans
                WHERE kind = 'proposed_plan' AND status = 'active'
          UNION SELECT thread_id FROM unknown_summary
        \(liveSubagents)\(liveRoster)
        ), kept(thread_id) AS (
          SELECT thread_id FROM active
          UNION
          SELECT \(parent) FROM kept
          JOIN orchestration_v2_projection_threads AS t ON t.thread_id = kept.thread_id
          WHERE \(parent) IS NOT NULL
        )
        """ : ""
        let columns = subagents ? """
        \(parent) AS parent_thread_id,
               (SELECT COUNT(*) FROM orchestration_v2_projection_subagents AS s
                WHERE s.thread_id = t.thread_id
                  AND s.status IN ('pending', 'running', 'waiting')) AS running_subagent_count,
               EXISTS (SELECT 1 FROM orchestration_v2_projection_subagents AS s
                       WHERE s.child_thread_id = t.thread_id
                         AND s.status IN ('pending', 'running', 'waiting')) AS subagent_running,
        """ : """
        \(lineage) AS parent_thread_id, 0 AS running_subagent_count, 0 AS subagent_running,
        """
        return """
    WITH \(recentOnly ? "RECURSIVE " : "")unknown_signals AS (
      SELECT v.thread_id, COALESCE(v.status, 'null') AS raw_state
      FROM orchestration_v2_projection_provider_turns AS v
      WHERE CASE
        WHEN v.status IN ('running', 'completed', 'failed', 'interrupted', 'cancelled') THEN 0
        WHEN v.status = 'pending' AND (
          EXISTS (SELECT 1 FROM orchestration_v2_projection_provider_turns AS running
                  WHERE running.thread_id = v.thread_id AND running.status = 'running')
          OR EXISTS (SELECT 1 FROM orchestration_v2_projection_provider_turns AS later
                     WHERE later.thread_id = v.thread_id
                       AND later.provider_thread_id = v.provider_thread_id
                       AND later.ordinal > v.ordinal AND later.completed_at IS NOT NULL
                       AND later.status IN ('completed', 'failed', 'interrupted', 'cancelled'))
        ) THEN 0 ELSE 1 END = 1
      UNION ALL
      SELECT thread_id, 'request-status:' || COALESCE(status, 'null')
      FROM orchestration_v2_projection_runtime_requests
      WHERE status IS NULL OR status NOT IN ('pending', 'resolved', 'expired', 'cancelled')
      UNION ALL
      SELECT thread_id, 'request-kind:' || COALESCE(kind, 'null')
      FROM orchestration_v2_projection_runtime_requests
      WHERE status = 'pending' AND resolved_at IS NULL
        AND (kind IS NULL OR kind NOT IN (
          'command', 'file-read', 'file-change', 'mcp-elicitation', 'permission',
          'user_input', 'dynamic_tool_call', 'auth_refresh'))
    ), unknown_summary AS (
      SELECT thread_id, GROUP_CONCAT(DISTINCT raw_state) AS unknown_turn_states
      FROM unknown_signals GROUP BY thread_id
    )\(recentCTEs)
    SELECT t.thread_id, t.title, t.project_id, p.title AS project_title, t.updated_at,
           CASE WHEN json_valid(t.payload_json)
                THEN json_extract(t.payload_json, '$.snoozedUntil') END AS snoozed_until,
           CASE WHEN json_valid(t.payload_json) THEN
                  CASE WHEN json_type(t.payload_json, '$.snoozedUntil') IS NULL
                         OR json_type(t.payload_json, '$.snoozedUntil') IN ('null', 'text')
                       THEN 1 ELSE 0 END
                ELSE 0 END AS snooze_valid,
           (SELECT COUNT(*) FROM orchestration_v2_projection_runtime_requests AS r
            WHERE r.thread_id = t.thread_id AND r.status = 'pending' AND r.resolved_at IS NULL
              AND r.kind IN ('command', 'file-read', 'file-change', 'mcp-elicitation', 'permission'))
             AS pending_approval_count,
           (SELECT COUNT(*) FROM orchestration_v2_projection_runtime_requests AS r
            WHERE r.thread_id = t.thread_id AND r.status = 'pending' AND r.resolved_at IS NULL
              AND r.kind = 'user_input') AS pending_user_input_count,
           EXISTS (SELECT 1 FROM orchestration_v2_projection_plans AS plan
                   WHERE plan.thread_id = t.thread_id AND plan.kind = 'proposed_plan'
                     AND plan.status = 'active') AS has_actionable_proposed_plan,
           EXISTS (SELECT 1 FROM orchestration_v2_projection_provider_turns AS v
                   WHERE v.thread_id = t.thread_id AND v.status = 'running') AS has_running,
           (SELECT MIN(v.started_at) FROM orchestration_v2_projection_provider_turns AS v
            WHERE v.thread_id = t.thread_id AND v.status = 'running') AS running_since,
           u.thread_id IS NOT NULL AS has_unknown_turn_state, u.unknown_turn_states,
           \(columns)
           \(roster ? backgroundTasksColumn : "NULL AS background_tasks,")
           COALESCE(CASE WHEN json_valid(t.payload_json) AND json_type(t.payload_json, '$.worktreePath') = 'text'
                         THEN json_extract(t.payload_json, '$.worktreePath') END,
                    \(projectRoot ? "p.workspace_root" : "NULL")) AS work_path,
           CASE WHEN EXISTS (
             SELECT 1 FROM orchestration_v2_projection_provider_turns AS v
             JOIN orchestration_v2_projection_provider_threads AS pt
               ON pt.provider_thread_id = v.provider_thread_id AND pt.thread_id = v.thread_id
             JOIN orchestration_v2_projection_provider_sessions AS s
               ON s.provider_session_id = pt.provider_session_id
             WHERE v.thread_id = t.thread_id AND v.status = 'running'
               AND pt.status = 'active' AND s.status IN ('ready', 'running')
           ) THEN 'running' END AS runtime_status
    FROM orchestration_v2_projection_threads AS t
    LEFT JOIN projection_projects AS p ON p.project_id = t.project_id
    LEFT JOIN unknown_summary AS u ON u.thread_id = t.thread_id
    WHERE t.deleted_at IS NULL AND t.archived_at IS NULL
      \(recentOnly ? "AND t.thread_id IN (SELECT thread_id FROM kept)" : "")
    ORDER BY t.updated_at DESC, t.thread_id;
    """
    }

    private static var defaultUserdataDirectory: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".t3/userdata")
    }

    private static func selectedPath(in directory: String) -> String {
        let v2 = (directory as NSString).appendingPathComponent("statev2.sqlite")
        return FileManager.default.fileExists(atPath: v2)
            ? v2 : (directory as NSString).appendingPathComponent("state.sqlite")
    }

    public static func defaultDatabasePath() -> String {
        selectedPath(in: defaultUserdataDirectory)
    }

    /// The app's statev2 read window: idle threads untouched this long are skipped (CPU spin, 2026-12-10).
    public static let recentThreadWindow: TimeInterval = 24 * 60 * 60
    /// nil reads every live thread.
    private let recentWindow: TimeInterval?
    private let now: @Sendable () -> Date

    public init(databasePath: String? = nil, recentWindow: TimeInterval? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.userdataDirectory = databasePath == nil ? Self.defaultUserdataDirectory : nil
        self.databasePath = databasePath ?? Self.defaultDatabasePath()
        self.recentWindow = recentWindow
        self.now = now
    }

    init(userdataDirectory: String, recentWindow: TimeInterval? = nil,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.userdataDirectory = userdataDirectory
        self.databasePath = Self.selectedPath(in: userdataDirectory)
        self.recentWindow = recentWindow
        self.now = now
    }

    deinit {
        close()
    }

    public func close() {
        lastRead = nil
        if let db = db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    private func ensureConnected() throws {
        if let userdataDirectory {
            let selected = Self.selectedPath(in: userdataDirectory)
            if selected != databasePath {
                close()
                databasePath = selected
            }
        }
        var info = stat()
        guard stat(databasePath, &info) == 0 else {
            close()
            throw T3DatabaseError.databaseNotFound(path: databasePath)
        }
        // An open connection keeps reading a replaced file, whose data_version never changes.
        let file = FileID(device: info.st_dev, inode: info.st_ino)
        if db != nil {
            if file == openedFile { return }
            close()
        }

        // URI open with mode=ro and readonly_shm=1
        // Percent-encode path characters according to RFC 3986 path segment rules
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#")
        let encodedPath = databasePath.addingPercentEncoding(withAllowedCharacters: allowed) ?? databasePath
        let uri = "file:\(encodedPath)?mode=ro&readonly_shm=1"

        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        var newDb: OpaquePointer?
        let openResult = sqlite3_open_v2(uri, &newDb, flags, nil)
        guard openResult == SQLITE_OK, let validDb = newDb else {
            let msg = newDb != nil ? String(cString: sqlite3_errmsg(newDb)) : "Unknown open error"
            if let newDb = newDb {
                sqlite3_close_v2(newDb)
            }
            throw T3DatabaseError.openFailed(code: openResult, message: msg)
        }

        // Bounded busy timeout (1000ms) shorter than default 2s polling interval
        sqlite3_busy_timeout(validDb, 1000)

        // Enforce query_only = 1
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(validDb, "PRAGMA query_only = 1;", nil, nil, &errMsg) != SQLITE_OK {
            let message = errMsg != nil ? String(cString: errMsg!) : "Unknown pragma error"
            sqlite3_free(errMsg)
            sqlite3_close_v2(validDb)
            throw T3DatabaseError.pragmaFailed(message: message)
        }

        // Assert sqlite3_db_readonly
        if sqlite3_db_readonly(validDb, "main") != 1 {
            sqlite3_close_v2(validDb)
            throw T3DatabaseError.notReadOnly
        }

        self.db = validDb
        openedFile = file
    }

    /// Changes whenever another connection has committed since this one last asked.
    private func dataVersion(in db: OpaquePointer) throws -> Int64 {
        var stmt: OpaquePointer?
        let result = sqlite3_prepare_v2(db, "PRAGMA data_version;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard result == SQLITE_OK else {
            throw T3DatabaseError.prepareFailed(code: result, message: String(cString: sqlite3_errmsg(db)))
        }
        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW else {
            throw T3DatabaseError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
        }
        return sqlite3_column_int64(stmt, 0)
    }

    private func runtimeSchemaIsAvailable(in db: OpaquePointer) throws -> Bool {
        try table("provider_session_runtime", in: db, has: ["thread_id", "status"])
    }

    private func table(_ name: String, in db: OpaquePointer, has required: Set<String>) throws -> Bool {
        var stmt: OpaquePointer?
        let result = sqlite3_prepare_v2(db, "PRAGMA table_info(\(name));", -1, &stmt, nil)
        guard result == SQLITE_OK, let validStmt = stmt else {
            throw T3DatabaseError.prepareFailed(code: result, message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(validStmt) }

        var columns = Set<String>()
        while true {
            switch sqlite3_step(validStmt) {
            case SQLITE_ROW:
                if let name = sqlite3_column_text(validStmt, 1) {
                    columns.insert(String(cString: name))
                }
            case SQLITE_DONE:
                return required.isSubset(of: columns)
            case let code:
                throw T3DatabaseError.stepFailed(code: code, message: String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private func prepareThreadQuery(in db: OpaquePointer) throws -> OpaquePointer {
        if try usesStateV2(in: db) {
            var stmt: OpaquePointer?
            let subagents = try table("orchestration_v2_projection_subagents", in: db,
                                      has: ["thread_id", "child_thread_id", "status"])
            let roster = try table("orchestration_v2_projection_provider_threads", in: db, has: ["payload_json"])
            let projectRoot = try table("projection_projects", in: db, has: ["workspace_root"])
            let query = Self.stateV2Query(subagents: subagents, roster: roster, projectRoot: projectRoot,
                                          recentOnly: recentWindow != nil)
            let result = sqlite3_prepare_v2(db, query, -1, &stmt, nil)
            guard result == SQLITE_OK, let stmt else {
                if let stmt { sqlite3_finalize(stmt) }
                throw T3DatabaseError.prepareFailed(code: result, message: String(cString: sqlite3_errmsg(db)))
            }
            if let recentWindow {
                let cutoff = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
                    .format(now().addingTimeInterval(-recentWindow))
                let bound = sqlite3_bind_text(stmt, 1, cutoff, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                guard bound == SQLITE_OK else {
                    sqlite3_finalize(stmt)
                    throw T3DatabaseError.prepareFailed(code: bound, message: String(cString: sqlite3_errmsg(db)))
                }
            }
            return stmt
        }
        let hasRuntimeSchema = try runtimeSchemaIsAvailable(in: db)
        let sql = hasRuntimeSchema ? Self.querySQL : Self.baseQuerySQL
        var stmt: OpaquePointer?
        var result = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)

        if result != SQLITE_OK, hasRuntimeSchema {
            if let stmt { sqlite3_finalize(stmt) }
            stmt = nil
            if try !runtimeSchemaIsAvailable(in: db) {
                result = sqlite3_prepare_v2(db, Self.baseQuerySQL, -1, &stmt, nil)
            }
        }

        guard result == SQLITE_OK, let validStmt = stmt else {
            throw T3DatabaseError.prepareFailed(code: result, message: String(cString: sqlite3_errmsg(db)))
        }
        return validStmt
    }

    private func usesStateV2(in db: OpaquePointer) throws -> Bool {
        if userdataDirectory != nil, (databasePath as NSString).lastPathComponent == "statev2.sqlite" {
            return true
        }
        var stmt: OpaquePointer?
        let result = sqlite3_prepare_v2(db, """
            SELECT 1 FROM sqlite_schema
            WHERE type = 'table' AND name GLOB 'orchestration_v2_projection_*' LIMIT 1;
            """, -1, &stmt, nil)
        guard result == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            throw T3DatabaseError.prepareFailed(code: result, message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        case let code:
            throw T3DatabaseError.stepFailed(code: code, message: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Entries without a text taskId and kind are dropped; anything unreadable is no entries.
    static func decodeBackgroundTasks(_ json: String) -> [BackgroundTask] {
        guard let entries = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] else { return [] }
        return entries.compactMap { entry in
            guard let taskId = entry["taskId"] as? String, let kind = entry["kind"] as? String else { return nil }
            return BackgroundTask(taskId: taskId, kind: kind, awaited: (entry["awaited"] as? NSNumber)?.intValue == 1)
        }
    }

    public func fetchThreads() throws -> [RawThreadRecord] {
        do {
            try ensureConnected()
            guard let db = self.db else {
                throw T3DatabaseError.openFailed(code: -1, message: "Connection handle is nil")
            }

            // Read before the query, so a commit during it is picked up next time.
            let version = try dataVersion(in: db)
            let readAt = now()
            if let lastRead, lastRead.dataVersion == version,
               (0..<Self.maxReuseAge).contains(readAt.timeIntervalSince(lastRead.at)) {
                return lastRead.records
            }

            queryCount += 1
            let validStmt = try prepareThreadQuery(in: db)

            defer {
                sqlite3_finalize(validStmt)
            }

            // Map column names to indices
            let columnCount = sqlite3_column_count(validStmt)
            var colMap = [String: Int32]()
            for i in 0..<columnCount {
                if let cName = sqlite3_column_name(validStmt, i) {
                    colMap[String(cString: cName)] = i
                }
            }

            let requiredColumns = [
                "thread_id", "title", "project_id", "project_title",
                "updated_at", "snoozed_until",
                "pending_approval_count", "pending_user_input_count",
                "has_actionable_proposed_plan",
                "has_running", "running_since", "has_unknown_turn_state", "unknown_turn_states",
                "runtime_status", "parent_thread_id", "running_subagent_count", "subagent_running"
            ]

            for req in requiredColumns {
                guard colMap[req] != nil else {
                    close()
                    throw T3DatabaseError.schemaMismatch(missingColumn: req)
                }
            }

            let threadIdIdx = colMap["thread_id"]!
            let titleIdx = colMap["title"]!
            let projectIdIdx = colMap["project_id"]!
            let projectTitleIdx = colMap["project_title"]!
            let updatedAtIdx = colMap["updated_at"]!
            let snoozedUntilIdx = colMap["snoozed_until"]!
            let pendingApprovalIdx = colMap["pending_approval_count"]!
            let pendingUserInputIdx = colMap["pending_user_input_count"]!
            let hasActionablePlanIdx = colMap["has_actionable_proposed_plan"]!
            let hasRunningIdx = colMap["has_running"]!
            let runningSinceIdx = colMap["running_since"]!
            let hasUnknownTurnStateIdx = colMap["has_unknown_turn_state"]!
            let unknownTurnStatesIdx = colMap["unknown_turn_states"]!
            let runtimeStatusIdx = colMap["runtime_status"]!
            let parentIdx = colMap["parent_thread_id"]!
            let runningSubagentsIdx = colMap["running_subagent_count"]!
            let subagentRunningIdx = colMap["subagent_running"]!
            let backgroundTasksIdx = colMap["background_tasks"]
            let workPathIdx = colMap["work_path"]

            var records = [RawThreadRecord]()

            func requiredText(_ index: Int32, named name: String) throws -> String {
                guard sqlite3_column_type(validStmt, index) == SQLITE_TEXT,
                      let value = sqlite3_column_text(validStmt, index) else {
                    throw T3DatabaseError.decodeFailed(reason: "Column '\(name)' must be text")
                }
                return String(cString: value)
            }

            func optionalText(_ index: Int32, named name: String) throws -> String? {
                let type = sqlite3_column_type(validStmt, index)
                guard type == SQLITE_NULL || type == SQLITE_TEXT else {
                    throw T3DatabaseError.decodeFailed(reason: "Column '\(name)' must be text or null")
                }
                guard type == SQLITE_TEXT, let value = sqlite3_column_text(validStmt, index) else {
                    return nil
                }
                return String(cString: value)
            }

            func requiredInteger(_ index: Int32, named name: String) throws -> Int {
                guard sqlite3_column_type(validStmt, index) == SQLITE_INTEGER else {
                    throw T3DatabaseError.decodeFailed(reason: "Column '\(name)' must be an integer")
                }
                return Int(sqlite3_column_int64(validStmt, index))
            }

            while true {
                let stepResult = sqlite3_step(validStmt)
                if stepResult == SQLITE_ROW {
                    if let index = colMap["snooze_valid"], try requiredInteger(index, named: "snooze_valid") != 1 {
                        throw T3DatabaseError.decodeFailed(reason: "snoozedUntil must be a JSON string or null")
                    }
                    let threadId = try requiredText(threadIdIdx, named: "thread_id")
                    let title = try requiredText(titleIdx, named: "title")
                    let projectId = try optionalText(projectIdIdx, named: "project_id")
                    let projectTitle = try optionalText(projectTitleIdx, named: "project_title")
                    let updatedAt = try optionalText(updatedAtIdx, named: "updated_at")
                    let snoozedUntil = try optionalText(snoozedUntilIdx, named: "snoozed_until")
                    let runningSince = try optionalText(runningSinceIdx, named: "running_since")
                    let pendingApproval = try requiredInteger(pendingApprovalIdx, named: "pending_approval_count")
                    let pendingUserInput = try requiredInteger(pendingUserInputIdx, named: "pending_user_input_count")
                    let hasActionablePlan = try requiredInteger(hasActionablePlanIdx, named: "has_actionable_proposed_plan") != 0
                    let hasRunning = try requiredInteger(hasRunningIdx, named: "has_running") != 0
                    let hasUnknownTurnState = try requiredInteger(hasUnknownTurnStateIdx, named: "has_unknown_turn_state") != 0
                    let unknownTurnStates = try optionalText(unknownTurnStatesIdx, named: "unknown_turn_states")
                    let runtimeStatus: String?
                    if sqlite3_column_type(validStmt, runtimeStatusIdx) == SQLITE_TEXT,
                       let value = sqlite3_column_text(validStmt, runtimeStatusIdx) {
                        runtimeStatus = String(cString: value)
                    } else {
                        runtimeStatus = nil
                    }

                    // An unexpected lineage value degrades to a top-level thread, not a read error.
                    let parentThreadId = sqlite3_column_type(validStmt, parentIdx) == SQLITE_TEXT
                        ? sqlite3_column_text(validStmt, parentIdx).map { String(cString: $0) } : nil
                    let runningSubagents = try requiredInteger(runningSubagentsIdx, named: "running_subagent_count")
                    let subagentRunning = try requiredInteger(subagentRunningIdx, named: "subagent_running") != 0
                    let backgroundTasks = backgroundTasksIdx.flatMap { index -> String? in
                        guard sqlite3_column_type(validStmt, index) == SQLITE_TEXT,
                              let value = sqlite3_column_text(validStmt, index) else { return nil }
                        return String(cString: value)
                    }.map(Self.decodeBackgroundTasks) ?? []
                    let workPath = workPathIdx.flatMap { index -> String? in
                        guard sqlite3_column_type(validStmt, index) == SQLITE_TEXT,
                              let value = sqlite3_column_text(validStmt, index) else { return nil }
                        return String(cString: value)
                    }
                    let record = RawThreadRecord(
                        threadId: threadId,
                        title: title,
                        projectId: projectId,
                        projectTitle: projectTitle,
                        updatedAtString: updatedAt,
                        snoozedUntilString: snoozedUntil,
                        pendingApprovalCount: pendingApproval,
                        pendingUserInputCount: pendingUserInput,
                        hasActionableProposedPlan: hasActionablePlan,
                        hasRunning: hasRunning,
                        runningSinceString: runningSince,
                        hasUnknownTurnState: hasUnknownTurnState,
                        runtimeStatus: runtimeStatus,
                        unknownTurnStates: unknownTurnStates,
                        parentThreadId: parentThreadId,
                        runningSubagentCount: runningSubagents,
                        subagentRunning: subagentRunning,
                        backgroundTasks: backgroundTasks,
                        workPath: workPath
                    )
                    records.append(record)
                } else if stepResult == SQLITE_DONE {
                    break
                } else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    close()
                    throw T3DatabaseError.stepFailed(code: stepResult, message: msg)
                }
            }

            lastRead = (records, version, readAt)
            return records
        } catch {
            close()
            throw error
        }
    }
}
