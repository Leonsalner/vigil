import Foundation

public enum ThreadState: Equatable, Hashable, Sendable {
    case waiting
    case working
    case unknown(reason: String)
    case idle

    public var sortPriority: Int {
        switch self {
        case .waiting: return 0
        case .working: return 1
        case .unknown: return 2
        case .idle: return 3
        }
    }

    public var displayTitle: String {
        switch self {
        case .waiting: return "Waiting on you"
        case .working: return "Working"
        case .unknown(let reason): return "Unknown (\(reason))"
        case .idle: return "Idle"
        }
    }

    public var badgeSymbolName: String {
        switch self {
        case .waiting: return "exclamationmark.circle.fill"
        case .working: return "bolt.fill"
        case .unknown: return "questionmark.circle.fill"
        case .idle: return "circle"
        }
    }
}

public enum AggregateState: Equatable, Hashable, Sendable {
    case waiting
    case working
    case unknown
    case idle

    public var systemSymbolName: String {
        switch self {
        case .waiting: return "exclamationmark.circle.fill"
        case .working: return "bolt.fill"
        case .unknown: return "questionmark.circle"
        case .idle: return "flame"
        }
    }
}

public enum ReadHealth: Equatable, Hashable, Sendable {
    case ok(at: Date)
    case stale(lastGood: Date, error: String)
    case unavailable(error: String)

    public var isHealthy: Bool {
        if case .ok = self { return true }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .ok:
            return nil
        case .stale(_, let error):
            return error
        case .unavailable(let error):
            return error
        }
    }
}

/// Why the latest T3 read failed, for display only; read behavior and D4 retention are unchanged.
public enum T3ReadProblem: Equatable, Sendable {
    /// `T3DatabaseError.databaseNotFound`: T3 is not installed or has not created its state yet.
    case notFound
    /// Any other failure: the file exists but could not be opened, queried or decoded.
    case unreadable

    public init(_ error: Error) {
        if case T3DatabaseError.databaseNotFound = error {
            self = .notFound
        } else {
            self = .unreadable
        }
    }
}

/// One entry of T3's persisted background roster (`pendingBackgroundTasks`, B13). Only the
/// id, kind and awaited flag are read; never the description.
public struct BackgroundTask: Equatable, Sendable {
    public let taskId: String
    public let kind: String
    public let awaited: Bool

    public init(taskId: String, kind: String, awaited: Bool = false) {
        self.taskId = taskId
        self.kind = kind
        self.awaited = awaited
    }
}

/// Which roster entries count as confirmed work (BG1, B13).
public enum BackgroundWork {
    /// An unflagged background command stops counting after this long; it may be a dev server.
    public static let commandBound: TimeInterval = 2 * 3_600
    static let countedKinds: Set<String> = ["subagent", "monitor", "background_task"]

    public static func counts(_ task: BackgroundTask, firstSeen: Date, now: Date) -> Bool {
        if task.awaited || countedKinds.contains(task.kind) { return true }
        return task.kind == "command" && now.timeIntervalSince(firstSeen) < commandBound
    }

    /// An unflagged command still listed past the bound: shown, but not keeping the Mac awake.
    public static func isOverdue(_ task: BackgroundTask, firstSeen: Date, now: Date) -> Bool {
        !task.awaited && task.kind == "command" && now.timeIntervalSince(firstSeen) >= commandBound
    }
}

public struct RawThreadRecord: Equatable, Sendable {
    public let threadId: String
    public let title: String
    public let projectId: String?
    public let projectTitle: String?
    public let updatedAtString: String?
    public let snoozedUntilString: String?
    public let pendingApprovalCount: Int
    public let pendingUserInputCount: Int
    public let hasActionableProposedPlan: Bool
    public let hasRunning: Bool
    public let runningSinceString: String?
    public let hasUnknownTurnState: Bool
    public let runtimeStatus: String?
    public let unknownTurnStates: String?
    /// The delegating thread (B50); nil for top-level threads and legacy T3.
    public let parentThreadId: String?
    /// This thread's delegated agents still marked running.
    public let runningSubagentCount: Int
    /// This thread's own agent row is marked running (covers agents with no turns).
    public let subagentRunning: Bool
    /// Background roster entries from this thread's live provider sessions (B13).
    public let backgroundTasks: [BackgroundTask]
    /// The thread's worktree, else its project's root (statev2 only); the agent CLI matches its cwd here.
    public let workPath: String?

    public init(
        threadId: String,
        title: String,
        projectId: String?,
        projectTitle: String?,
        updatedAtString: String?,
        snoozedUntilString: String?,
        pendingApprovalCount: Int,
        pendingUserInputCount: Int,
        hasActionableProposedPlan: Bool,
        hasRunning: Bool,
        runningSinceString: String?,
        hasUnknownTurnState: Bool,
        runtimeStatus: String? = nil,
        unknownTurnStates: String? = nil,
        parentThreadId: String? = nil,
        runningSubagentCount: Int = 0,
        subagentRunning: Bool = false,
        backgroundTasks: [BackgroundTask] = [],
        workPath: String? = nil
    ) {
        self.backgroundTasks = backgroundTasks
        self.workPath = workPath
        self.threadId = threadId
        self.title = title
        self.projectId = projectId
        self.projectTitle = projectTitle
        self.updatedAtString = updatedAtString
        self.snoozedUntilString = snoozedUntilString
        self.pendingApprovalCount = pendingApprovalCount
        self.pendingUserInputCount = pendingUserInputCount
        self.hasActionableProposedPlan = hasActionableProposedPlan
        self.hasRunning = hasRunning
        self.runningSinceString = runningSinceString
        self.hasUnknownTurnState = hasUnknownTurnState
        self.runtimeStatus = runtimeStatus
        self.unknownTurnStates = unknownTurnStates
        self.parentThreadId = parentThreadId
        self.runningSubagentCount = runningSubagentCount
        self.subagentRunning = subagentRunning
    }
}

public struct ThreadSummary: Identifiable, Equatable, Sendable {
    public var id: String { threadId }
    public let threadId: String
    public let title: String
    public let projectId: String?
    public let projectTitle: String?
    public let updatedAt: Date?
    public let snoozedUntil: Date?
    public let isMuted: Bool
    public let pendingApprovalCount: Int
    public let pendingUserInputCount: Int
    public let hasActionableProposedPlan: Bool
    public let hasRunning: Bool
    public let runningSince: Date?
    public let hasUnknownTurnState: Bool
    public let state: ThreadState
    public let observedStateSince: Date
    public let runtimeStatus: String?
    public let parentThreadId: String?
    public let runningSubagentCount: Int
    public let subagentRunning: Bool
    /// Roster entries counted as confirmed work on a live session (B13).
    public let backgroundWorkCount: Int
    /// When each roster entry was first seen, carried between reads; memory only.
    public let backgroundFirstSeen: [String: Date]
    /// An unflagged background command has run past `BackgroundWork.commandBound`.
    public let hasOverdueBackgroundCommand: Bool
    /// The thread's worktree, else its project's root; nil on legacy T3.
    public let workPath: String?

    public init(
        threadId: String,
        title: String,
        projectId: String?,
        projectTitle: String?,
        updatedAt: Date?,
        snoozedUntil: Date?,
        isMuted: Bool,
        pendingApprovalCount: Int,
        pendingUserInputCount: Int,
        hasActionableProposedPlan: Bool,
        hasRunning: Bool,
        runningSince: Date?,
        hasUnknownTurnState: Bool,
        state: ThreadState,
        observedStateSince: Date,
        runtimeStatus: String? = nil,
        parentThreadId: String? = nil,
        runningSubagentCount: Int = 0,
        subagentRunning: Bool = false,
        backgroundWorkCount: Int = 0,
        backgroundFirstSeen: [String: Date] = [:],
        hasOverdueBackgroundCommand: Bool = false,
        workPath: String? = nil
    ) {
        self.workPath = workPath
        self.backgroundWorkCount = backgroundWorkCount
        self.backgroundFirstSeen = backgroundFirstSeen
        self.hasOverdueBackgroundCommand = hasOverdueBackgroundCommand
        self.threadId = threadId
        self.title = title
        self.projectId = projectId
        self.projectTitle = projectTitle
        self.updatedAt = updatedAt
        self.snoozedUntil = snoozedUntil
        self.isMuted = isMuted
        self.pendingApprovalCount = pendingApprovalCount
        self.pendingUserInputCount = pendingUserInputCount
        self.hasActionableProposedPlan = hasActionableProposedPlan
        self.hasRunning = hasRunning
        self.runningSince = runningSince
        self.hasUnknownTurnState = hasUnknownTurnState
        self.state = state
        self.observedStateSince = observedStateSince
        self.runtimeStatus = runtimeStatus
        self.parentThreadId = parentThreadId
        self.runningSubagentCount = runningSubagentCount
        self.subagentRunning = subagentRunning
    }

    public var displayProject: String {
        if let projectTitle = projectTitle, !projectTitle.isEmpty {
            return projectTitle
        }
        if let projectId = projectId, !projectId.isEmpty {
            return projectId
        }
        return "No Project"
    }

    /// A running turn on a live session, or counted background work on one (B13).
    public var isConfirmedWorking: Bool {
        state == .working && (runtimeStatus == "running" || backgroundWorkCount > 0)
    }

    public var isUncorroboratedWorking: Bool {
        state == .working && !isConfirmedWorking
    }

    /// Work that postpones the stop grace but never starts a hold: an uncorroborated working row,
    /// running agents counted on this thread, or this agent's own running agent row (B50, B52).
    public var hasRunningAgentActivity: Bool {
        isUncorroboratedWorking || runningSubagentCount > 0 || subagentRunning
    }

    public func formattedDuration(relativeTo now: Date = Date()) -> String {
        switch state {
        case .working:
            guard let runningSince = runningSince else {
                return "--"
            }
            let elapsed = now.timeIntervalSince(runningSince)
            if elapsed < 0 { return "--" }
            return Self.formatTimeInterval(elapsed)
        case .waiting:
            let elapsed = now.timeIntervalSince(observedStateSince)
            if elapsed < 0 { return "--" }
            return "observed " + Self.formatTimeInterval(elapsed)
        case .idle:
            let elapsed = now.timeIntervalSince(observedStateSince)
            if elapsed < 0 { return "--" }
            return "observed " + Self.formatTimeInterval(elapsed)
        case .unknown:
            return "--"
        }
    }

    public static func formatTimeInterval(_ interval: TimeInterval) -> String {
        let totalSeconds = Int(interval)
        if totalSeconds < 60 {
            return "< 1m"
        }
        let minutes = (totalSeconds / 60) % 60
        let hours = totalSeconds / 3600
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }
}

public enum StateDeriver: Sendable {
    public static func parseISO8601(_ string: String?) -> Date? {
        guard let string = string?.trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty else {
            return nil
        }
        return parseInternetDate(string)
    }

    /// Runs once per date column per thread per poll; a formatter per call pegged a core.
    static func parseInternetDate(_ string: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string))
            ?? (try? Date.ISO8601FormatStyle().parse(string))
    }

    public static func deriveState(from record: RawThreadRecord) -> ThreadState {
        if record.hasUnknownTurnState {
            guard let states = record.unknownTurnStates, !states.isEmpty else {
                return .unknown(reason: "unrecognised turn state")
            }
            return .unknown(reason: "unrecognised turn state: \(states)")
        }
        // A delegated agent's proposed plan is its result for the parent, not a request to you.
        let planNeedsYou = record.hasActionableProposedPlan && record.parentThreadId == nil
        if record.pendingApprovalCount > 0 || record.pendingUserInputCount > 0 || planNeedsYou {
            return .waiting
        }
        if record.hasRunning {
            return .working
        }
        return .idle
    }

    public static func deriveSummary(
        from record: RawThreadRecord,
        now: Date,
        existingSummary: ThreadSummary?,
        hadReadGap: Bool
    ) -> ThreadSummary {
        // B13: counted background work makes an idle thread working; first-seen times carry over.
        var firstSeen: [String: Date] = [:]
        for task in record.backgroundTasks {
            firstSeen[task.taskId] = min(existingSummary?.backgroundFirstSeen[task.taskId] ?? now, now)
        }
        let background = record.backgroundTasks.filter {
            BackgroundWork.counts($0, firstSeen: firstSeen[$0.taskId] ?? now, now: now)
        }.count
        let overdue = record.backgroundTasks.contains {
            BackgroundWork.isOverdue($0, firstSeen: firstSeen[$0.taskId] ?? now, now: now)
        }
        var state = deriveState(from: record)
        if state == .idle, background > 0 { state = .working }
        let snoozedUntil = parseISO8601(record.snoozedUntilString)
        let isMuted = (snoozedUntil != nil && snoozedUntil! > now)
        let updatedAt = parseISO8601(record.updatedAtString)
        let runningSince = parseISO8601(record.runningSinceString)

        let observedSince: Date
        if hadReadGap {
            observedSince = now
        } else if let existing = existingSummary, existing.state == state {
            observedSince = existing.observedStateSince
        } else {
            observedSince = now
        }

        return ThreadSummary(
            threadId: record.threadId,
            title: record.title,
            projectId: record.projectId,
            projectTitle: record.projectTitle,
            updatedAt: updatedAt,
            snoozedUntil: snoozedUntil,
            isMuted: isMuted,
            pendingApprovalCount: record.pendingApprovalCount,
            pendingUserInputCount: record.pendingUserInputCount,
            hasActionableProposedPlan: record.hasActionableProposedPlan && record.parentThreadId == nil,
            hasRunning: record.hasRunning,
            runningSince: runningSince,
            hasUnknownTurnState: record.hasUnknownTurnState,
            state: state,
            observedStateSince: observedSince,
            runtimeStatus: record.runtimeStatus,
            parentThreadId: record.parentThreadId,
            runningSubagentCount: record.runningSubagentCount,
            subagentRunning: record.subagentRunning,
            backgroundWorkCount: background,
            backgroundFirstSeen: firstSeen,
            hasOverdueBackgroundCommand: overdue,
            workPath: record.workPath
        )
    }

    public static func sortSummaries(_ summaries: [ThreadSummary]) -> [ThreadSummary] {
        return summaries.sorted { (a, b) -> Bool in
            if a.state.sortPriority != b.state.sortPriority {
                return a.state.sortPriority < b.state.sortPriority
            }
            // Within same priority group: recency (updated_at desc, nulls last)
            switch (a.updatedAt, b.updatedAt) {
            case let (da?, db?):
                if da != db {
                    return da > db
                }
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                break
            }
            // Stable ID tie-breaker
            return a.threadId < b.threadId
        }
    }

    /// Threads worth a glance: working, waiting or unknown. Snoozed threads count as closed.
    public static func attentionThreads(_ summaries: [ThreadSummary]) -> [ThreadSummary] {
        summaries.filter { !$0.isMuted && $0.state != .idle }
    }

    /// Threads not closed by a snooze: neither snoozed nor under a listed snoozed ancestor (B52 decision B).
    public static func openThreads(_ summaries: [ThreadSummary]) -> [ThreadSummary] {
        let byId = Dictionary(summaries.map { ($0.threadId, $0) }, uniquingKeysWith: { first, _ in first })
        return summaries.filter { summary in
            var seen: Set<String> = []
            var current: ThreadSummary? = summary
            while let thread = current, seen.insert(thread.threadId).inserted {
                if thread.isMuted { return false }
                current = thread.parentThreadId.flatMap { byId[$0] }
            }
            return true
        }
    }

    public static func computeAggregate(summaries: [ThreadSummary], health: ReadHealth) -> AggregateState {
        // Failed tracking overrides aggregate to unknown
        guard health.isHealthy else {
            return .unknown
        }

        var hasWorking = false
        var hasUnknown = false

        for summary in openThreads(summaries) {
            switch summary.state {
            case .waiting:
                return .waiting // Highest priority
            case .working:
                hasWorking = true
            case .unknown:
                hasUnknown = true
            case .idle:
                break
            }
        }

        if hasWorking {
            return .working
        }
        if hasUnknown {
            return .unknown
        }
        return .idle
    }
}

public struct AttentionCounts: Equatable, Sendable {
    public let working: Int
    public let waiting: Int
    public let unknown: Int

    public init(working: Int, waiting: Int, unknown: Int) {
        self.working = working
        self.waiting = waiting
        self.unknown = unknown
    }

    /// Counts top-level groups (B50): a parent waiting on its agents counts as working.
    public init(_ summaries: [ThreadSummary]) {
        self.init(groups: ThreadGroups.attention(summaries))
    }

    init(groups: [ThreadGroup]) {
        var working = 0, waiting = 0, unknown = 0
        for group in groups {
            switch group.rollup {
            case .working, .waitingOnAgents: working += 1
            case .needsYou: waiting += 1
            case .unknown: unknown += 1
            case .idle: break
            }
        }
        self.init(working: working, waiting: waiting, unknown: unknown)
    }

    /// "1 working · 2 waiting", omitting zero parts; nil when nothing needs attention.
    public var headerText: String? {
        let parts = [(working, "working"), (waiting, "waiting"), (unknown, "unknown")]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1)" }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Delegated agents (B50)

/// A row's state with its delegated agents folded in.
public enum GroupRollup: Equatable, Sendable {
    /// `reason` is nil when the row's own thread needs you; otherwise the agent's request.
    case needsYou(reason: String?, since: Date)
    case working
    case waitingOnAgents(count: Int, confirmed: Bool, since: Date?)
    case unknown(reason: String)
    case idle

    var priority: Int {
        switch self {
        case .needsYou: 0
        case .working, .waitingOnAgents: 1
        case .unknown: 2
        case .idle: 3
        }
    }
}

/// One panel row: a thread, its rollup, and its listed agent rows.
public struct ThreadGroup: Identifiable, Equatable, Sendable {
    public var id: String { thread.threadId }
    public let thread: ThreadSummary
    public let rollup: GroupRollup
    /// Direct agents still working or unknown; finished ones are not counted.
    public let agentCount: Int
    /// Agent rows listed under a top-level row; deeper agents fold into these.
    public let children: [ThreadGroup]
    /// The latest update anywhere in the group.
    let latestUpdate: Date?

    /// The trailing "N agents", hidden when the status line already says "Waiting on N agents".
    var shownAgentCount: Int {
        if case .waitingOnAgents = rollup { return 0 }
        return agentCount
    }
}

public enum ThreadGroups {
    private struct Node {
        let thread: ThreadSummary
        let kids: [Node]
        /// Running agents T3 counts for this thread that are snoozed, so not shown.
        var snoozedAgents = 0
        var descendants: [ThreadSummary] { kids.flatMap { [$0.thread] + $0.descendants } }
        var rollup: GroupRollup { ThreadGroups.rollup(thread, kids: kids, snoozedAgents: snoozedAgents) }
        /// Direct agents still working, waiting on their own agents, or unknown.
        var activeKids: Int {
            kids.filter {
                switch $0.rollup {
                case .working, .waitingOnAgents, .unknown: true
                case .needsYou, .idle: false
                }
            }.count
        }
    }

    /// Top-level groups in panel order. A thread whose parent is not listed stays top-level.
    public static func make(_ summaries: [ThreadSummary], snoozedAgents: [String: Int] = [:]) -> [ThreadGroup] {
        let sorted = StateDeriver.sortSummaries(summaries)
        let ids = Set(sorted.map(\.threadId))
        var kidsByParent: [String: [ThreadSummary]] = [:]
        for summary in sorted {
            if let parent = summary.parentThreadId, parent != summary.threadId, ids.contains(parent) {
                kidsByParent[parent, default: []].append(summary)
            }
        }
        var visited = Set<String>()
        func node(_ thread: ThreadSummary) -> Node {
            visited.insert(thread.threadId)
            let kids = (kidsByParent[thread.threadId] ?? []).filter { !visited.contains($0.threadId) }
            kids.forEach { visited.insert($0.threadId) }
            return Node(thread: thread, kids: kids.map(node), snoozedAgents: snoozedAgents[thread.threadId] ?? 0)
        }
        var roots: [Node] = []
        for summary in sorted where !ids.contains(summary.parentThreadId ?? "") || summary.parentThreadId == summary.threadId {
            roots.append(node(summary))
        }
        // Threads only reachable through a parent cycle become top-level.
        for summary in sorted where !visited.contains(summary.threadId) {
            roots.append(node(summary))
        }
        return roots.map { root in
            let children = root.kids.map {
                ThreadGroup(thread: $0.thread, rollup: $0.rollup, agentCount: $0.activeKids,
                            children: [], latestUpdate: $0.thread.updatedAt)
            }
            let latest = ([root.thread] + root.descendants).compactMap(\.updatedAt).max()
            return ThreadGroup(thread: root.thread, rollup: root.rollup, agentCount: root.activeKids,
                               children: children, latestUpdate: latest)
        }.sorted { a, b in
            if a.rollup.priority != b.rollup.priority { return a.rollup.priority < b.rollup.priority }
            switch (a.latestUpdate, b.latestUpdate) {
            case let (da?, db?) where da != db: return da > db
            case (.some, .none): return true
            case (.none, .some): return false
            default: return a.thread.threadId < b.thread.threadId
            }
        }
    }

    /// Groups worth a glance, built from the threads the icon counts: a snoozed thread mutes itself
    /// and its agents, so a snoozed agent under an unsnoozed parent counts nowhere.
    public static func attention(_ summaries: [ThreadSummary]) -> [ThreadGroup] {
        let open = StateDeriver.openThreads(summaries)
        let openIds = Set(open.map(\.threadId))
        var snoozedAgents: [String: Int] = [:]
        for summary in summaries where summary.subagentRunning && !openIds.contains(summary.threadId) {
            if let parent = summary.parentThreadId { snoozedAgents[parent, default: 0] += 1 }
        }
        return make(open, snoozedAgents: snoozedAgents).filter { $0.rollup != .idle }
    }

    /// A single thread with no agents, for rows built outside a group.
    static func leaf(_ thread: ThreadSummary) -> ThreadGroup {
        ThreadGroup(thread: thread, rollup: rollup(thread, kids: []), agentCount: 0, children: [], latestUpdate: thread.updatedAt)
    }

    private static func rollup(_ thread: ThreadSummary, kids: [Node], snoozedAgents: Int = 0) -> GroupRollup {
        let descendants = kids.flatMap { [$0.thread] + $0.descendants }
        if thread.state == .waiting {
            return .needsYou(reason: nil, since: thread.observedStateSince)
        }
        let waiting = descendants.filter { $0.state == .waiting }
        if let since = waiting.map(\.observedStateSince).min() {
            let reason = waiting.contains { $0.pendingApprovalCount > 0 } ? "Agent needs approval"
                : waiting.contains { $0.pendingUserInputCount > 0 } ? "Agent needs your reply" : "Agent needs you"
            return .needsYou(reason: reason, since: since)
        }
        if thread.state == .working {
            return .working
        }
        let count = max(Node(thread: thread, kids: kids).activeKids, thread.runningSubagentCount - snoozedAgents)
        if thread.state == .idle, count > 0 {
            return .waitingOnAgents(count: count, confirmed: descendants.contains(where: \.isConfirmedWorking),
                                    since: descendants.compactMap(\.runningSince).min())
        }
        // An agent with no turns of its own (a native Workflow) is running by its agent row.
        if thread.state == .idle, thread.subagentRunning {
            return .working
        }
        if case .unknown(let reason) = thread.state {
            return .unknown(reason: reason)
        }
        for descendant in descendants {
            if case .unknown(let reason) = descendant.state { return .unknown(reason: reason) }
        }
        return .idle
    }
}
