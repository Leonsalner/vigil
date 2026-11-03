import Foundation

/// 1.1 phase 2 (B41): an agent asks, through `vigil sleep`, for the Mac to sleep now or once its
/// thread finishes. Pure: time comes in as `now` (for display) and `uptime` (a monotonic clock
/// that times the countdown and the time away). In memory only.
public struct AgentSleepRule: Equatable, Sendable {
    public static let countdown: TimeInterval = 15
    /// Input this soon after the countdown starts doesn't cancel it: releasing the Return key
    /// that ran `vigil sleep now` lands just after the request.
    public static let inputGrace: TimeInterval = 2

    public struct Request: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case now
            case whenDone(threadID: String)
        }

        public var kind: Kind
        /// The requesting thread's title; nil shows as "agent".
        public var title: String?

        public init(_ kind: Kind, title: String? = nil) {
            self.kind = kind
            self.title = title
        }

        public var threadID: String? {
            if case .whenDone(let id) = kind { id } else { nil }
        }

        public var displayTitle: String { title.flatMap { $0.isEmpty ? nil : $0 } ?? "agent" }
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case waiting(Request)
        case counting(Request, startUptime: TimeInterval, endsAt: Date)
    }

    public typealias Action = ReleaseSleepRule.Action

    public private(set) var phase: Phase = .idle
    /// Bumped by every new request, so a notification belongs to one countdown.
    public private(set) var generation = 0
    private var waitReason: String?

    public init() {}

    public var request: Request? {
        switch phase {
        case .idle: nil
        case .waiting(let request), .counting(let request, _, _): request
        }
    }

    /// A newer request always replaces an older one.
    public mutating func request(_ request: Request, now: Date, uptime: TimeInterval) -> String {
        let replaced = self.request != nil ? " (replaces the earlier request)" : ""
        generation += 1
        waitReason = nil
        switch request.kind {
        case .now:
            startCountdown(request, now: now, uptime: uptime)
            return "requested now by \(request.displayTitle); countdown \(Int(Self.countdown)) s\(replaced)"
        case .whenDone(let id):
            phase = .waiting(request)
            return "requested when \(id) finishes\(replaced)"
        }
    }

    /// Nil when nothing was pending.
    public mutating func cancel(_ reason: String) -> String? {
        guard request != nil else { return nil }
        phase = .idle
        waitReason = nil
        return "cancelled: \(reason)"
    }

    public struct Inputs: Equatable, Sendable {
        public var enabled: Bool
        public var threads: [ThreadSummary]
        public var health: ReadHealth
        /// This tick installs a successful T3 poll. A when-done sleep fires only on one, so a
        /// cached snapshot never authorizes it.
        public var freshRead: Bool

        public init(enabled: Bool, threads: [ThreadSummary], health: ReadHealth, freshRead: Bool = true) {
            self.enabled = enabled
            self.threads = threads
            self.health = health
            self.freshRead = freshRead
        }
    }

    public mutating func step(_ inputs: Inputs, now: Date, uptime: TimeInterval, idleSeconds: () -> TimeInterval) -> Action {
        guard let request else { return .none }
        if !inputs.enabled { return cancel("setting off").map(Action.log) ?? .none }
        switch phase {
        case .idle:
            return .none
        case .waiting:
            if let reason = Self.blocker(request, threads: inputs.threads, health: inputs.health) {
                guard reason != waitReason else { return .none }
                waitReason = reason
                return .log("waiting: \(reason)")
            }
            startCountdown(request, now: now, uptime: uptime)
            return .log("\(request.displayTitle) finished; countdown \(Int(Self.countdown)) s")
        case .counting(_, let start, _):
            let elapsed = uptime - start
            // Any keyboard or mouse input after the first 2 s of the countdown cancels it.
            if elapsed > Self.inputGrace, idleSeconds() < elapsed - Self.inputGrace {
                return cancel("user active").map(Action.log) ?? .none
            }
            if case .whenDone = request.kind,
               let reason = Self.blocker(request, threads: inputs.threads, health: inputs.health) {
                phase = .waiting(request)
                waitReason = reason
                return .log("countdown stopped, waiting again: \(reason)")
            }
            guard elapsed >= Self.countdown else { return .none }
            if case .whenDone = request.kind, !inputs.freshRead { return .none }
            phase = .idle
            waitReason = nil
            return .requestSleep
        }
    }

    private mutating func startCountdown(_ request: Request, now: Date, uptime: TimeInterval) {
        phase = .counting(request, startUptime: uptime, endsAt: now.addingTimeInterval(Self.countdown))
    }

    /// What keeps a when-done request waiting; `now` requests never wait.
    public static func blocker(_ request: Request, threads: [ThreadSummary], health: ReadHealth) -> String? {
        guard let id = request.threadID else { return nil }
        if !health.isHealthy { return "T3 read unhealthy" }
        if let thread = threads.first(where: { $0.threadId == id }), isStillWorking(thread) { return "thread working" }
        // A thread waiting on the user never blocks an agent's request.
        return AfterWorkSleepRule.threadBlocker(threads: threads, health: health, waitingBlocks: false)
    }

    /// A running turn, counted background work (B13) or running agents.
    public static func isStillWorking(_ thread: ThreadSummary) -> Bool {
        thread.state == .working || thread.hasRunning || thread.backgroundWorkCount > 0
            || thread.runningSubagentCount > 0 || thread.subagentRunning
    }

    /// Whole seconds left in a countdown, rounded up.
    public static func secondsLeft(_ endsAt: Date, now: Date) -> Int {
        max(0, Int(endsAt.timeIntervalSince(now).rounded(.up)))
    }

    public enum Match: Equatable, Sendable {
        case one(ThreadSummary)
        case none
        case several([String])
    }

    /// The working thread whose worktree (else project root) holds `cwd`; the deepest path wins.
    public static func match(cwd: String, threads: [ThreadSummary]) -> Match {
        let cwd = normalized(cwd)
        let candidates = threads.compactMap { thread -> (ThreadSummary, Int)? in
            guard thread.state == .working, let path = thread.workPath.map(normalized), !path.isEmpty else { return nil }
            let inside = cwd == path || cwd.hasPrefix(path == "/" ? "/" : path + "/")
            return inside ? (thread, path.count) : nil
        }
        guard let deepest = candidates.map(\.1).max() else { return .none }
        let best = candidates.filter { $0.1 == deepest }.map(\.0)
        return best.count == 1 ? .one(best[0]) : .several(best.map(\.threadId))
    }

    /// Symlinks are resolved on both sides, so a worktree T3 recorded through a link still
    /// matches the shell's physical cwd.
    static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
