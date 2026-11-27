import Foundation

/// The `vigil` command's exit codes.
public enum CLIExit {
    public static let ok: Int32 = 0
    public static let usage: Int32 = 1
    public static let notRunning: Int32 = 2
    public static let refused: Int32 = 3
}

/// The account ids, in display order.
public enum CLIAccounts {
    public static let all = ["codex", "codex2", "claude", "claude2", "antigravity", "devin"]

    public static let filterNames = ["codex", "codex1", "codex2", "claude", "claude1", "claude2", "antigravity", "agy", "devin"]

    /// Short names typed for an account: `agy` is Antigravity's command name.
    public static func canonical(_ name: String) -> String {
        name == "agy" ? "antigravity" : name
    }

    public static func matching(_ name: String) -> [String]? {
        let name = canonical(name)
        switch name {
        case "codex", "claude", "antigravity": return all.filter { provider(of: $0) == name }
        case "codex1": return ["codex"]
        case "claude1": return ["claude"]
        case "codex2", "claude2", "devin": return [name]
        default: return nil
        }
    }

    public static func provider(of account: String) -> String {
        switch account {
        case "codex", "codex2": "codex"
        case "claude", "claude2": "claude"
        case "antigravity": "antigravity"
        case "devin": "devin"
        default: "unknown"
        }
    }
}

/// One request line from the CLI to the app.
public struct CLIRequest: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable { case limits, refresh, status, sleep, hold, reset }
    public enum SleepAction: String, Codable, Sendable {
        case now
        case whenDone = "when-done"
        case cancel
    }
    public enum HoldAction: String, Codable, Sendable { case start, cancel, status }

    public var command: Command
    /// `refresh` or `reset`: one account id; nil refreshes every account.
    public var account: String?
    /// `reset` only: allowed only by the app's opt-in setting.
    public var force: Bool?
    /// `sleep` only.
    public var sleep: SleepAction?
    /// `sleep when-done --thread <id>`.
    public var thread: String?
    /// `sleep`: the caller's working directory, matched to a T3 thread's worktree.
    public var cwd: String?
    /// `hold` only.
    public var hold: HoldAction?
    /// `hold start`: hold for this many seconds. With neither this nor `until`, hold until cancelled.
    public var seconds: Int?
    /// `hold start`: hold until this time (the CLI resolves the clock time).
    public var until: Date?
    /// Timed `hold start` only: `--sleep` (true) or `--no-sleep` (false); nil uses the app's setting.
    public var sleepAtEnd: Bool?

    public init(_ command: Command, account: String? = nil, sleep: SleepAction? = nil, thread: String? = nil, cwd: String? = nil,
                hold: HoldAction? = nil, seconds: Int? = nil, until: Date? = nil, force: Bool? = nil, sleepAtEnd: Bool? = nil) {
        self.sleepAtEnd = sleepAtEnd
        self.force = force
        self.command = command
        self.account = account
        self.sleep = sleep
        self.thread = thread
        self.cwd = cwd
        self.hold = hold
        self.seconds = seconds
        self.until = until
    }
}

/// One response line. Exactly one of the payloads is set, or `error`.
public struct CLIResponse: Codable, Equatable, Sendable {
    public var limits: LimitsReport?
    public var refresh: RefreshReport?
    public var status: StatusReport?
    public var sleep: SleepReport?
    public var reset: ResetReport?
    public var hold: HoldReport?
    public var error: String?
    /// Turned down on purpose (exit 3), for example a setting that is off.
    public var refused: String?

    public init(limits: LimitsReport? = nil, refresh: RefreshReport? = nil, status: StatusReport? = nil,
                sleep: SleepReport? = nil, hold: HoldReport? = nil, reset: ResetReport? = nil, error: String? = nil, refused: String? = nil) {
        self.reset = reset
        self.limits = limits
        self.refresh = refresh
        self.status = status
        self.sleep = sleep
        self.hold = hold
        self.error = error
        self.refused = refused
    }
}

public struct ResetReport: Codable, Equatable, Sendable {
    public var message: String
    public var success: Bool

    public init(message: String, success: Bool = false) {
        self.message = message
        self.success = success
    }
}

/// A pending agent sleep request (`vigil sleep`, `vigil status`).
public struct PendingSleep: Codable, Equatable, Sendable {
    /// `now` or `when-done`.
    public var kind: String
    /// `countdown` or `waiting`.
    public var phase: String
    public var thread: String?
    public var title: String
    /// Countdown only.
    public var secondsLeft: Int?

    public init(kind: String, phase: String, thread: String? = nil, title: String, secondsLeft: Int? = nil) {
        self.kind = kind
        self.phase = phase
        self.thread = thread
        self.title = title
        self.secondsLeft = secondsLeft
    }
}

public struct SleepReport: Codable, Equatable, Sendable {
    /// The request now pending; nil after `cancel`.
    public var pending: PendingSleep?
    /// `cancel` only: whether a request was pending.
    public var cancelled: Bool?

    public init(pending: PendingSleep? = nil, cancelled: Bool? = nil) {
        self.pending = pending
        self.cancelled = cancelled
    }
}

/// The manual keep-awake hold after a `vigil hold` command: the same hold the panel's Keep awake menu sets.
public struct HoldReport: Codable, Equatable, Sendable {
    /// `automatic`, `untilDismissed`, `untilLidOpens` or `until`.
    public var kind: String
    /// `until` only.
    public var until: Date?
    /// `until` only, by Vigil's clock.
    public var secondsLeft: Int?
    /// Whether Vigil holds the Mac awake now (a battery cutoff can pause a hold).
    public var awake: Bool
    /// The panel's awake line.
    public var reason: String
    /// `cancel` only: whether a manual hold was active.
    public var cancelled: Bool?
    /// `until` only: whether the Mac sleeps when this hold ends (if the user is away and agents are done).
    public var sleepAtEnd: Bool?
    /// Whether an ended hold's sleep is pending (agents still working, or Vigil's assertion releasing).
    public var sleepPending: Bool?

    public init(kind: String, until: Date? = nil, secondsLeft: Int? = nil, awake: Bool, reason: String, cancelled: Bool? = nil,
                sleepAtEnd: Bool? = nil, sleepPending: Bool? = nil) {
        self.sleepAtEnd = sleepAtEnd
        self.sleepPending = sleepPending
        self.kind = kind
        self.until = until
        self.secondsLeft = secondsLeft
        self.awake = awake
        self.reason = reason
        self.cancelled = cancelled
    }
}

/// Reads `vigil hold` durations and clock times.
public enum HoldInput {
    /// The panel's Custom… hold allows up to 1440 minutes; the CLI keeps the same cap.
    public static let maxSeconds = 24 * 60 * 60

    /// "90s", "30m", "2h", "1h30m", "1h 30m", "45 min"; a bare number is minutes, like Custom….
    /// nil when unreadable, zero or over 24 h.
    public static func seconds(_ text: String) -> Int? {
        guard text.range(of: #"[0-9]\s+[0-9]|[A-Za-z]\s+[A-Za-z]"#, options: .regularExpression) == nil else { return nil }
        let text = text.lowercased().filter { !$0.isWhitespace }
        guard !text.isEmpty else { return nil }
        if text.allSatisfy({ ("0"..."9").contains($0) }) {
            guard let minutes = Int(text), minutes <= maxSeconds / 60 else { return nil }
            return valid(minutes * 60)
        }
        let units: [String: Int] = ["s": 1, "sec": 1, "secs": 1, "m": 60, "min": 60, "mins": 60, "h": 3600, "hr": 3600, "hrs": 3600]
        var total = 0, number = "", unit = ""
        func flush() -> Bool {
            guard let value = Int(number), let scale = units[unit], value <= maxSeconds else { return false }
            total += value * scale
            number = ""; unit = ""
            return true
        }
        for character in text {
            if ("0"..."9").contains(character) {
                if !unit.isEmpty, !flush() { return nil }
                number.append(character)
            } else if character.isASCII, character.isLetter, !number.isEmpty {
                unit.append(character)
            } else {
                return nil
            }
        }
        guard flush() else { return nil }
        return valid(total)
    }

    private static func valid(_ seconds: Int) -> Int? { (1...maxSeconds).contains(seconds) ? seconds : nil }

    /// "18:30", "9:05", "18", "6:30pm", "6pm", "12am": the next such time after `now`, so a time
    /// already past today (or now exactly) means tomorrow. nil when unreadable.
    public static func clock(_ text: String, now: Date, calendar: Calendar = .current) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.range(of: #"^[0-9]{1,2}(:[0-9]{2})?\s*(am|pm)?$"#, options: .regularExpression) != nil else { return nil }
        var text = trimmed.filter { !$0.isWhitespace }
        var meridiem: String?
        for suffix in ["am", "pm"] where text.hasSuffix(suffix) {
            meridiem = suffix
            text.removeLast(2)
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let digits = { (part: String) in !part.isEmpty && part.allSatisfy { ("0"..."9").contains($0) } }
        guard parts.count <= 2, parts.allSatisfy(digits), parts[0].count <= 2, parts.count == 1 || parts[1].count == 2,
              var hour = Int(parts[0]), let minute = parts.count == 2 ? Int(parts[1]) : 0, minute < 60 else { return nil }
        if let meridiem {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (meridiem == "pm" ? 12 : 0)
        }
        guard (0...23).contains(hour) else { return nil }
        return calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: 0), matchingPolicy: .nextTime)
    }
}

/// `vigil limits`: identity-free per-account limits. No credentials, emails, organisations,
/// account or credit ids, nicknames or raw provider replies.
public struct LimitsReport: Codable, Equatable, Sendable {
    public var version = 1
    public var vigilRunning: Bool
    public var generatedAt: Date
    public var accounts: [AccountLimits]

    public init(vigilRunning: Bool, generatedAt: Date, accounts: [AccountLimits]) {
        self.vigilRunning = vigilRunning
        self.generatedAt = generatedAt
        self.accounts = accounts
    }
}

public struct BankedResetLimits: Codable, Equatable, Sendable {
    public var count: Int
    public var soonestExpiry: Date?

    public init(count: Int, soonestExpiry: Date? = nil) {
        self.count = count
        self.soonestExpiry = soonestExpiry
    }
}

public struct AccountLimits: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        /// Read by a probe this session and not stale.
        case fresh
        /// Last-known values: from the cache file, stale, or kept after a failed refresh.
        case cached
        /// No values and the last refresh failed (or the account isn't set up).
        case failed
        /// The account is turned off in Vigil.
        case disabled
        /// No values yet and no error (first read pending).
        case unknown
    }

    public var id: String
    public var provider: String
    public var status: Status
    public var refreshing: Bool
    public var lastSuccess: Date?
    public var ageSeconds: Int?
    /// Fixed display text only, never a provider reply.
    public var error: String?
    /// T3 provider instance ids whose configured home is this account's folder; nil when unknown.
    public var t3Instances: [String]?
    public var windows: [WindowLimits]
    public var bankedResets: BankedResetLimits?
    public var unavailableBuckets: [UnavailableBucket]?

    public init(
        id: String, status: Status, refreshing: Bool = false, lastSuccess: Date? = nil, ageSeconds: Int? = nil,
        error: String? = nil, t3Instances: [String]? = nil, windows: [WindowLimits] = [], bankedResets: BankedResetLimits? = nil, unavailableBuckets: [UnavailableBucket]? = nil
    ) {
        self.id = id
        self.provider = CLIAccounts.provider(of: id)
        self.status = status
        self.refreshing = refreshing
        self.lastSuccess = lastSuccess
        self.ageSeconds = ageSeconds
        self.error = error
        self.t3Instances = t3Instances
        self.windows = windows
        self.bankedResets = bankedResets
        self.unavailableBuckets = unavailableBuckets
    }
}

public struct UnavailableBucket: Codable, Equatable, Sendable {
    public let bucketID: String
    public let displayName: String
    public let group: String
    public let rawWindow: String
    public let usedPercent: Double?
    public let resetsAt: Date?
    public let observedAt: Date
    public let reason: String
    public init(bucketID: String, displayName: String, group: String, rawWindow: String, usedPercent: Double?, resetsAt: Date?, observedAt: Date, reason: String) {
        self.bucketID = bucketID; self.displayName = displayName; self.group = group; self.rawWindow = rawWindow
        self.usedPercent = usedPercent; self.resetsAt = resetsAt; self.observedAt = observedAt; self.reason = reason
    }
}

public struct WindowLimits: Codable, Equatable, Sendable {
    /// `fiveHour`, `weekly`, `model` or `bucket`.
    public var kind: String
    /// Model windows only: the provider's model id.
    public var model: String?
    public var bucketID: String?
    public var displayName: String?
    public var group: String?
    public var rawWindow: String?
    public var usedPercent: Double
    public var windowMinutes: Int
    public var resetsAt: Date?
    public var observedAt: Date
    public var pace: WindowPace?
    /// LF1: the learned outlook to reset, when this fresh reading has one.
    public var learnedForecast: LearnedForecastInfo?

    public init(kind: String, model: String? = nil, usedPercent: Double, windowMinutes: Int, resetsAt: Date?, observedAt: Date,
                pace: WindowPace? = nil, learnedForecast: LearnedForecastInfo? = nil,
                bucketID: String? = nil, displayName: String? = nil, group: String? = nil, rawWindow: String? = nil) {
        self.kind = kind
        self.model = model
        self.bucketID = bucketID; self.displayName = displayName; self.group = group; self.rawWindow = rawWindow
        self.usedPercent = usedPercent
        self.windowMinutes = windowMinutes
        self.resetsAt = resetsAt
        self.observedAt = observedAt
        self.pace = pace
        self.learnedForecast = learnedForecast
    }

    /// Its reset has passed (or, with no reset time, a full window has elapsed): the value is
    /// spent and reads as unknown, so it is left out.
    public func isSpent(at now: Date) -> Bool {
        if let resetsAt { return resetsAt <= now }
        return now.timeIntervalSince(observedAt) >= Double(windowMinutes) * 60
    }
}

/// PF1 pace and its two conditional projections, without internal account/history keys.
public struct WindowPace: Codable, Equatable, Sendable {
    public enum Position: String, Codable, Sendable {
        case below, on, above, unknown

        public var text: String {
            switch self {
            case .below: "Below even pace"
            case .on: "At even pace"
            case .above: "Above even pace"
            case .unknown: "Pace unknown"
            }
        }

        /// Compact `vigil limits` wording; nil when unknown.
        public var short: String? {
            switch self {
            case .below: "below pace"
            case .on: "at pace"
            case .above: "above pace"
            case .unknown: nil
            }
        }
    }

    public struct Projection: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable {
            case runsOut, aroundReset, lasts, limitReached, resetDue, unavailable
            case tooEarly, collecting, tooLittle, invalidated
        }

        public var label: String
        public var state: State
        public var runsOutAt: Date?
        public var remainingPercent: Double?
        /// Fixed PF1 invalidation reason, when the window baseline changed.
        public var reason: String?

        public init(label: String, state: State, runsOutAt: Date? = nil,
                    remainingPercent: Double? = nil, reason: String? = nil) {
            self.label = label
            self.state = state
            self.runsOutAt = runsOutAt
            self.remainingPercent = remainingPercent
            self.reason = reason
        }
    }

    public var position: Position
    public var elapsedPercent: Double?
    public var average: Projection
    public var recent: Projection

    public init(position: Position, elapsedPercent: Double? = nil, average: Projection, recent: Projection) {
        self.position = position
        self.elapsedPercent = elapsedPercent
        self.average = average
        self.recent = recent
    }
}

/// LF1 learned outlook: the usual rhythm projected from `observedAt` to the reset at `targetAt`.
/// Ready values only when the rhythm beat both PF1 projections on earlier windows.
public struct LearnedForecastInfo: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case learning, ready }

    public var state: State
    public var method = "rhythm-v1"
    public var observedAt: Date
    public var targetAt: Date
    /// Distinct local days with usable history.
    public var historyDays: Int
    public var projectedUsedPercent: Double?
    /// Rough past spread of earlier windows, not a calibrated interval.
    public var rangeLowPercent: Double?
    public var rangeHighPercent: Double?
    public var runsOutAt: Date?

    public init(state: State, observedAt: Date, targetAt: Date, historyDays: Int, projectedUsedPercent: Double? = nil,
                rangeLowPercent: Double? = nil, rangeHighPercent: Double? = nil, runsOutAt: Date? = nil) {
        self.state = state
        self.observedAt = observedAt
        self.targetAt = targetAt
        self.historyDays = historyDays
        self.projectedUsedPercent = projectedUsedPercent
        self.rangeLowPercent = rangeLowPercent
        self.rangeHighPercent = rangeHighPercent
        self.runsOutAt = runsOutAt
    }

    /// The compact `vigil limits` suffix; nil while learning.
    public var short: String? {
        guard state == .ready else { return nil }
        if let runsOutAt { return "likely out ~\(CLIText.clock(runsOutAt))" }
        return projectedUsedPercent.map { "usually ~\(Self.percent($0))" }
    }

    /// The `--full` line.
    public var full: String {
        guard state == .ready, let projected = projectedUsedPercent else {
            return "learning · \(historyDays) day\(historyDays == 1 ? "" : "s")"
        }
        let head = runsOutAt.map { "likely runs out ~\(CLIText.clock($0))" } ?? "usually ends ~\(Self.percent(projected))"
        guard let low = rangeLowPercent, let high = rangeHighPercent else { return head }
        return "\(head) · range \(Self.whole(low))–\(Self.percent(high))"
    }

    static func whole(_ value: Double) -> String { "\(Int(value.rounded()))" }
    static func percent(_ value: Double) -> String { "\(whole(value))%" }
}

public struct RefreshReport: Codable, Equatable, Sendable {
    public struct Skip: Codable, Equatable, Sendable {
        public var account: String
        /// `disabled`, `not set up`, `refreshing`, `cooldown`, `paused` or `unavailable`.
        public var reason: String
        public var secondsLeft: Int?

        public init(account: String, reason: String, secondsLeft: Int? = nil) {
            self.account = account
            self.reason = reason
            self.secondsLeft = secondsLeft
        }
    }

    public var started: [String]
    public var skipped: [Skip]

    public init(started: [String], skipped: [Skip]) {
        self.started = started
        self.skipped = skipped
    }
}

public struct StatusReport: Codable, Equatable, Sendable {
    public struct Agents: Codable, Equatable, Sendable {
        public var working: Int
        public var waiting: Int
        public var unknown: Int

        public init(working: Int, waiting: Int, unknown: Int) {
            self.working = working
            self.waiting = waiting
            self.unknown = unknown
        }
    }

    public struct T3: Codable, Equatable, Sendable {
        public var healthy: Bool
        public var error: String?

        public init(healthy: Bool, error: String? = nil) {
            self.healthy = healthy
            self.error = error
        }
    }

    public var version = 1
    public var awake: Bool
    /// The panel's awake-line wording.
    public var reason: String
    public var agents: Agents
    public var t3: T3
    /// An agent sleep request, if one is pending.
    public var sleep: PendingSleep?

    public init(awake: Bool, reason: String, agents: Agents, t3: T3, sleep: PendingSleep? = nil) {
        self.awake = awake
        self.reason = reason
        self.agents = agents
        self.t3 = t3
        self.sleep = sleep
    }
}

public enum CLIJSON {
    public static func encoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
