import Foundation

/// The user's notification settings as one snapshot (cycle 5).
public struct NotificationPrefs: Equatable, Sendable {
    public static let availableThresholds = [50, 70, 80, 90, 95]

    public var needsYou: Bool
    public var usageHigh: Bool
    /// Percent used that counts as high.
    public var usageThreshold: Int
    public var usageReset: Bool
    public var holdEnding: Bool
    public var resetExpiry: Bool
    public var holdEndedAwake: Bool
    /// Provider incidents and recoveries (PI1).
    public var providerIncident: Bool

    public init(
        needsYou: Bool = true, usageHigh: Bool = true, usageThreshold: Int = 90,
        usageReset: Bool = true, holdEnding: Bool = true, resetExpiry: Bool = false,
        holdEndedAwake: Bool = false, providerIncident: Bool = true
    ) {
        self.needsYou = needsYou
        self.usageHigh = usageHigh
        self.usageThreshold = usageThreshold
        self.usageReset = usageReset
        self.holdEnding = holdEnding
        self.resetExpiry = resetExpiry
        self.holdEndedAwake = holdEndedAwake
        self.providerIncident = providerIncident
    }
}

/// One notification to post. `groupID` is set for needs-you, so a click can open that row.
public struct VigilNotification: Equatable, Sendable {
    public let id: String
    public let title: String
    public let body: String
    public let groupID: String?
    /// Set on the agent sleep countdown, whose notification has a Cancel button.
    public let categoryID: String?

    /// The agent sleep notification's category and its Cancel action.
    public static let agentSleepCategory = "agent-sleep"
    public static let cancelSleepAction = "cancel-sleep"
    /// Passed to `onClick` when Cancel is chosen, in place of a group id.
    public static let cancelSleepClick = "vigil.cancel-agent-sleep"
    public static let bankedResetCategory = "cli-banked-reset"
    public static let resetAction = "use-banked-reset"
    public static let declineResetAction = "decline-banked-reset"
    static let resetYesClick = "vigil.reset.yes."
    static let resetNoClick = "vigil.reset.no."

    public static func bankedResetPrompt(id: String, name: String) -> VigilNotification {
        VigilNotification(id: id, title: "An agent wants to use a banked reset on \(name)",
                          body: "Use one banked reset? This can't be undone.", categoryID: bankedResetCategory)
    }

    /// Notification Center thread shared by every needs-you banner, so they stack as one group.
    public static let needsYouThread = "needs-you"

    /// Needs-you banners share one thread; other kinds keep the app's default group.
    public var threadID: String? { groupID == nil ? nil : Self.needsYouThread }

    public init(id: String, title: String, body: String, groupID: String? = nil, categoryID: String? = nil) {
        self.id = id
        self.title = title
        self.body = body
        self.groupID = groupID
        self.categoryID = categoryID
    }

    /// The countdown's notification; posted only when notifications are already allowed.
    public static func agentSleep(_ request: AgentSleepRule.Request) -> VigilNotification {
        let by = request.title.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
        return VigilNotification(
            id: "agent-sleep", title: "Mac sleeps in \(Int(AgentSleepRule.countdown)) s",
            body: "Sleep requested by agent\(by). Any keyboard or mouse input cancels.",
            categoryID: agentSleepCategory
        )
    }
    /// Turning sleep back on did not read back off; one per episode.
    public static let restoreFailed = VigilNotification(
        id: "closed-lid-restore-failed", title: "Sleep may still be disabled",
        body: "Run sudo pmset -a disablesleep 0 in Terminal."
    )
}

/// Which events to notify about, with the dedupe state. Pure: no clocks, storage or system
/// calls. Every event is marked as seen whether or not its setting is on, so turning a setting
/// on never sends a burst; banked expiry is the exception and is evaluated only while on.
/// The first look after launch is silent for agents and limits.
public struct NotificationRules {
    public static let holdLead: TimeInterval = 5 * 60
    public static let expiryLead: TimeInterval = 24 * 60 * 60
    /// A reset time that moves later by more than this means the window was reset early.
    public static let resetJump: TimeInterval = 10 * 60

    struct LimitMark: Equatable {
        /// The window has reached the threshold and been announced (or seen with the setting off);
        /// it stays set through dips below the threshold until the window actually resets.
        var high: Bool
        var resetsAt: Date?
        /// The latest reset time already acted on; a reading that still carries it is not a new reset.
        var consumedReset: Date?
    }

    /// Top-level groups currently needing you; nil until the first healthy look.
    private(set) var waitingIDs: Set<String>?
    private(set) var limits: [String: LimitMark] = [:]
    /// The threshold used on the last look; lowering it marks limits already above it as seen.
    private(set) var lastThreshold: Int?
    /// The timed hold end last seen with more than the lead left; only that hold can notify.
    private(set) var armedHoldEnd: Date?
    private(set) var notifiedHoldEnd: Date?
    /// The ended timed hold last seen, so each one counts once whether or not its setting is on.
    private(set) var notifiedHoldEndedAt: Date?
    /// A hold-ended event first seen later than this after its end is stale and stays silent.
    public static let holdEndedFreshness: TimeInterval = 60
    /// `<account>:<epochSeconds>`; saved by the caller so a relaunch never repeats one.
    public private(set) var notifiedExpiries: Set<String>

    public init(notifiedExpiries: Set<String> = []) {
        self.notifiedExpiries = notifiedExpiries
    }

    /// `groups` are the attention groups (`ThreadGroups.attention`); `healthy` is false while T3
    /// reads fail, which leaves the agent state untouched.
    public mutating func evaluate(
        groups: [ThreadGroup], healthy: Bool, accounts: [MenuBarAccountInput], hold: KeepAwakeHold,
        prefs: NotificationPrefs, now: Date, hiddenAntigravityBucketIDs: Set<String> = []
    ) -> (post: [VigilNotification], remove: [String]) {
        var post: [VigilNotification] = []
        var remove: [String] = []
        for id in hiddenAntigravityBucketIDs.sorted() {
            let key = Self.limitKey(.antigravity, .bucket(id))
            if limits.removeValue(forKey: key) != nil { remove.append(Self.highID(key)) }
        }
        if healthy { needsYou(groups, prefs: prefs, now: now, post: &post, remove: &remove) }
        let lowered = lastThreshold.map { prefs.usageThreshold < $0 } ?? false
        lastThreshold = prefs.usageThreshold
        for account in accounts { usage(account, prefs: prefs, thresholdLowered: lowered, now: now, post: &post, remove: &remove) }
        holdEnding(hold, prefs: prefs, now: now, post: &post)
        notifiedExpiries = notifiedExpiries.filter { Self.expiryEpoch($0).map { $0 > now.timeIntervalSince1970 } ?? false }
        if prefs.resetExpiry {
            for account in accounts { expiry(account, now: now, post: &post) }
        }
        return (post, remove)
    }

    // MARK: Agents

    private mutating func needsYou(
        _ groups: [ThreadGroup], prefs: NotificationPrefs, now: Date,
        post: inout [VigilNotification], remove: inout [String]
    ) {
        let waiting = groups.filter { if case .needsYou = $0.rollup { true } else { false } }
        let ids = Set(waiting.map(\.id))
        defer { waitingIDs = ids }
        guard let previous = waitingIDs else { return }
        if prefs.needsYou {
            for group in waiting where !previous.contains(group.id) {
                post.append(Self.needsYouNotification(group, now: now))
            }
        }
        remove += previous.subtracting(ids).sorted().map(Self.needsYouID)
    }

    static func needsYouID(_ groupID: String) -> String { "needs-you.\(groupID)" }

    static func needsYouNotification(_ group: ThreadGroup, now: Date) -> VigilNotification {
        VigilNotification(
            id: needsYouID(group.id), title: group.thread.title,
            body: ThreadRowText(group, now: now).secondary, groupID: group.id
        )
    }

    // MARK: Usage

    static func limitKey(_ account: AccountRef, _ kind: MenuBarWindowKind) -> String {
        switch kind {
        case .fiveHour: "\(account.rawValue):fiveHour"
        case .weekly: "\(account.rawValue):weekly"
        case .model(let id): "\(account.rawValue):model:\(id)"
        case .bucket(let id): "\(account.rawValue):bucket:\(id)"
        }
    }

    /// Fresh windows only: a degraded account or a retained window never changes anything.
    /// When the threshold was just lowered, windows already above it count as seen, silently.
    /// A high banner is removed once its window resets, unless a new one replaces it.
    private mutating func usage(
        _ account: MenuBarAccountInput, prefs: NotificationPrefs, thresholdLowered: Bool, now: Date,
        post: inout [VigilNotification], remove: inout [String]
    ) {
        guard account.hasReading, !account.isDegraded else { return }
        let threshold = Double(prefs.usageThreshold)
        for input in account.windows where !account.isRetained(input) {
            guard let percent = MenuBarReadoutFormatter.validPercent(input.window) else { continue }
            let key = Self.limitKey(account.account, input.kind)
            let window = input.window
            let isHigh = percent >= threshold
            guard let mark = limits[key] else {
                limits[key] = LimitMark(high: isHigh, resetsAt: window.resetsAt)
                continue
            }
            if mark.high {
                let didReset = Self.didReset(from: mark.resetsAt, to: window)
                if didReset {
                    // The same reset time again is the old window, not a new one.
                    if isHigh, prefs.usageHigh, window.resetsAt != mark.resetsAt {
                        post.append(Self.highNotification(account, input, percent: percent, now: now))
                    } else {
                        remove.append(Self.highID(key))
                    }
                    if !isHigh, prefs.usageReset { post.append(Self.resetNotification(account, input, percent: percent)) }
                }
                if didReset {
                    limits[key] = Self.afterReset(mark, window, isHigh: isHigh)
                } else if mark.resetsAt == nil, window.resetsAt == nil {
                    // No reset time to detect a reset with: a drop below the threshold re-arms instead.
                    if !isHigh { remove.append(Self.highID(key)) }
                    limits[key] = LimitMark(high: isHigh, resetsAt: nil, consumedReset: mark.consumedReset)
                } else {
                    limits[key] = LimitMark(high: true, resetsAt: Self.unspent(window.resetsAt, mark.consumedReset) ?? mark.resetsAt,
                                            consumedReset: mark.consumedReset)
                }
            } else {
                if isHigh, prefs.usageHigh, !thresholdLowered { post.append(Self.highNotification(account, input, percent: percent, now: now)) }
                limits[key] = LimitMark(high: isHigh, resetsAt: Self.unspent(window.resetsAt, mark.consumedReset), consumedReset: mark.consumedReset)
            }
        }
    }

    /// The old reset time is spent: keeping it would count every later reading as a reset, so it is
    /// remembered as consumed and a reading that still carries it is ignored.
    private static func afterReset(_ mark: LimitMark, _ window: UsageWindow, isHigh: Bool) -> LimitMark {
        let consumed = [mark.resetsAt, mark.consumedReset].compactMap { $0 }.max()
        return LimitMark(high: isHigh, resetsAt: unspent(window.resetsAt, consumed), consumedReset: consumed)
    }

    private static func unspent(_ reset: Date?, _ consumed: Date?) -> Date? {
        guard let reset else { return nil }
        if let consumed, reset <= consumed { return nil }
        return reset
    }

    /// The reading was taken at or after the stored reset, or the reset moved much later.
    /// The reading's own time is used, so a tick past the reset time on an old reading is not one.
    static func didReset(from stored: Date?, to window: UsageWindow) -> Bool {
        guard let stored else { return false }
        if window.observedAt >= stored { return true }
        guard let next = window.resetsAt else { return false }
        return next.timeIntervalSince(stored) > resetJump
    }

    private static func limitName(_ account: MenuBarAccountInput, _ input: MenuBarWindowInput) -> String {
        "\(MenuBarReadoutFormatter.accountHeading(account)): \(MenuBarReadoutFormatter.windowName(input.kind, input.name))"
    }

    static func highID(_ key: String) -> String { "usage-high.\(key)" }

    static func highNotification(
        _ account: MenuBarAccountInput, _ input: MenuBarWindowInput, percent: Double, now: Date
    ) -> VigilNotification {
        VigilNotification(
            id: highID(limitKey(account.account, input.kind)),
            title: "\(limitName(account, input)) at \(MenuBarText.percent(percent))",
            body: UsageFormat.reset(input.window.resetsAt, used: percent, now: now) + "."
        )
    }

    static func resetNotification(_ account: MenuBarAccountInput, _ input: MenuBarWindowInput, percent: Double) -> VigilNotification {
        VigilNotification(
            id: "usage-reset.\(limitKey(account.account, input.kind))",
            title: "\(limitName(account, input)) reset",
            body: "Now at \(MenuBarText.percent(percent))."
        )
    }

    // MARK: Keep awake

    private mutating func holdEnding(_ hold: KeepAwakeHold, prefs: NotificationPrefs, now: Date, post: inout [VigilNotification]) {
        guard case .until(let end) = hold else {
            armedHoldEnd = nil
            return
        }
        let left = end.timeIntervalSince(now)
        guard end != notifiedHoldEnd, left > 0 else { return }
        if left > Self.holdLead {
            armedHoldEnd = end
            return
        }
        // A hold first seen with the lead or less left was just set: mark it silently.
        if armedHoldEnd == end, prefs.holdEnding { post.append(Self.holdNotification(end: end, now: now)) }
        notifiedHoldEnd = end
    }

    /// Kept apart from `evaluate` so account changes there don't touch it.
    /// `sleepPending`: PS1a will sleep the Mac once the agents finish, if the user stays away.
    public mutating func evaluateHoldEnded(
        _ ended: EndedTimedHold?, decision: KeepAwakeDecision, prefs: NotificationPrefs, now: Date, sleepPending: Bool = false
    ) -> [VigilNotification] {
        guard let ended, decision.hold, ended.end != notifiedHoldEndedAt else { return [] }
        notifiedHoldEndedAt = ended.end
        guard prefs.holdEndedAwake, now.timeIntervalSince(ended.end) < Self.holdEndedFreshness else { return [] }
        return [VigilNotification(
            id: "hold-ended-awake",
            title: ended.summary(decision: decision, now: now),
            body: sleepPending ? "When they finish, the Mac sleeps if you’re still away." : "Vigil lets the Mac sleep when they stop."
        )]
    }

    static func holdNotification(end: Date, now: Date) -> VigilNotification {
        let minutes = max(1, Int((end.timeIntervalSince(now) / 60).rounded(.up)))
        return VigilNotification(
            id: "hold-ending",
            title: "Keep-awake ends in \(minutes) min",
            body: "Timed hold ends at \(end.formatted(date: .omitted, time: .shortened)). Extend it from the menu bar."
        )
    }

    // MARK: Banked resets

    private mutating func expiry(_ account: MenuBarAccountInput, now: Date, post: inout [VigilNotification]) {
        guard account.hasReading, !account.isDegraded, let banked = account.bankedResets else { return }
        for reset in banked.available {
            guard let expiry = reset.expiry, expiry > now, expiry.timeIntervalSince(now) <= Self.expiryLead else { continue }
            let epoch = Int(expiry.timeIntervalSince1970)
            let key = "\(account.account.rawValue):\(epoch)"
            guard !notifiedExpiries.contains(key) else { continue }
            notifiedExpiries.insert(key)
            post.append(Self.expiryNotification(account, expiry: expiry, now: now))
        }
    }

    static func expiryEpoch(_ key: String) -> TimeInterval? {
        key.split(separator: ":").last.flatMap { TimeInterval(String($0)) }
    }

    static func expiryNotification(_ account: MenuBarAccountInput, expiry: Date, now: Date) -> VigilNotification {
        let left = expiry.timeIntervalSince(now)
        let span = left >= 3_600 ? "\(Int(left / 3_600))h" : "\(max(1, Int(left / 60)))m"
        return VigilNotification(
            id: "reset-expiry.\(account.account.rawValue).\(Int(expiry.timeIntervalSince1970))",
            title: "\(MenuBarReadoutFormatter.accountHeading(account)): banked reset expires in \(span)",
            body: "Expires \(expiryDate(expiry)). Use it from the panel."
        )
    }

    /// Short banner date, e.g. "Tue 28 Oct at 09:20" (order follows the locale).
    static func expiryDate(_ date: Date, locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()
        style.locale = locale
        style.timeZone = timeZone
        return date.formatted(style)
    }
}
