import VigilCLICore
import Foundation

// MARK: - Settings (1.0d, Ideate round 12)

/// The small icon after a limit's value: a clock for the 5-hour window, a calendar for the weekly one.
public enum MenuBarLimitMarker: Hashable, Sendable {
    case fiveHour
    case weekly

    public static let fiveHourDefault = false
    public static let weeklyDefault = true

    public var symbol: String { self == .fiveHour ? "clock" : "calendar" }
    public var label: String { self == .fiveHour ? "clock" : "calendar" }

    /// A stored Bool, or a pre-toggle choice string: "none" is off, any other choice is on.
    static func load(_ value: Any?, default fallback: Bool) -> Bool {
        if let flag = value as? Bool { return flag }
        if let choice = value as? String { return choice != "none" }
        return fallback
    }
}

/// Which configured usage rows may draw their window marker.
public enum MenuBarMarkerScope: String, CaseIterable, Sendable {
    case allLimits
    case ownRule

    public static let defaultValue = MenuBarMarkerScope.allLimits

    public var label: String { self == .allLimits ? "All limits" : "Limits with their own rule" }
}

/// Where the marker icon sits: with the value's lowered tag line, or centered in the row.
public enum MenuBarMarkerPosition: String, CaseIterable, Sendable {
    case inline
    case centered

    public static let defaultValue = MenuBarMarkerPosition.inline

    public var label: String { self == .inline ? "Inline" : "Centered" }
}

/// Gear › Menu bar: what the status item shows next to its glyph.
public enum MenuBarMode: String, CaseIterable, Sendable {
    case status = "statusOnly"
    case usage = "usage"
    case both = "statusAndUsage"

    public static let defaultValue = MenuBarMode.both

    public var label: String {
        switch self {
        case .status: "Agent status"
        case .usage: "Usage limits"
        case .both: "Both"
        }
    }
}

public enum MenuBarProvider: String, Hashable, Sendable {
    case codex
    case claude
    case antigravity
    case devin

    public var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .antigravity: "Antigravity"
        case .devin: "Devin"
        }
    }

    public var usageSource: String {
        switch self {
        case .codex: "Codex app-server"
        case .claude: "Claude Code usage (experimental)"
        case .antigravity: "agy /usage"
        case .devin: "Devin CLI cache"
        }
    }
}

/// A usage window as the readout names it. Model windows carry Claude's normalized model id.
public enum MenuBarWindowKind: Hashable, Comparable, Sendable {
    case fiveHour
    case weekly
    case model(String)
    case bucket(String)

    /// Tie order for Highest used: five-hour, weekly, then models by id.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.model(a), .model(b)), let (.bucket(a), .bucket(b)): a < b
        default: lhs.rank < rhs.rank
        }
    }

    private var rank: Int {
        switch self {
        case .fiveHour: 0
        case .weekly: 1
        case .model: 2
        case .bucket: 3
        }
    }
}

/// One menu-bar limit: an account's window, or that account's highest used limit.
/// Stored as `<account>:<kind>` with kind `fiveHour`, `weekly`, `highest` or `model:<id>`.
public struct MenuBarLimit: Hashable, Comparable, Sendable {
    public enum Kind: Hashable, Sendable {
        case window(MenuBarWindowKind)
        case highest
    }

    public var account: AccountRef
    public var kind: Kind

    public init(_ account: AccountRef, _ kind: Kind) {
        self.account = account
        self.kind = kind
    }

    /// Ticked limits and their rule; nil means "use Show usage".
    public typealias Selection = [MenuBarLimit: MenuBarShowUsage?]

    public static let defaultSelection: Selection = [
        MenuBarLimit(.codex, .window(.fiveHour)): nil,
        MenuBarLimit(.codex2, .window(.fiveHour)): nil,
        MenuBarLimit(.claude, .window(.fiveHour)): nil,
    ]
    public static let allHighest: Selection = Dictionary(uniqueKeysWithValues: [AccountRef.codex, .codex2, .claude, .claude2].map { (MenuBarLimit($0, .highest), nil) })

    /// Codex 1 → Codex 2 → Claude → Claude 2; within an account 5-hour, Weekly, models by id, Highest used.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        let order = AccountRef.allCases
        if lhs.account != rhs.account {
            return (order.firstIndex(of: lhs.account) ?? 0) < (order.firstIndex(of: rhs.account) ?? 0)
        }
        switch (lhs.kind, rhs.kind) {
        case let (.window(a), .window(b)): return a < b
        case (.window, .highest): return true
        default: return false
        }
    }

    public var rawValue: String {
        let kind = switch kind {
        case .window(.fiveHour): "fiveHour"
        case .window(.weekly): "weekly"
        case .window(.model(let id)): "model:\(id)"
        case .window(.bucket(let id)): "bucket:\(id)"
        case .highest: "highest"
        }
        return "\(account.rawValue):\(kind)"
    }

    public init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard let account = AccountRef(rawValue: parts[0]), parts.count >= 2 else { return nil }
        switch (parts[1], parts.count) {
        case ("fiveHour", 2): self.init(account, .window(.fiveHour))
        case ("weekly", 2): self.init(account, .window(.weekly))
        case ("highest", 2): self.init(account, .highest)
        case ("model", 3) where !parts[2].isEmpty: self.init(account, .window(.model(parts[2])))
        case ("bucket", 3) where account == .antigravity && AntigravityBucket.validID(parts[2]):
            // Duration comes from the reported window, never an ID suffix.
            self.init(account, .window(.bucket(parts[2])))
        default: return nil
        }
    }

    /// The column or row title inside its account: "5-hour", "Weekly", "Opus weekly", "Highest used".
    public func menuLabel(modelName: String? = nil) -> String {
        switch kind {
        case .window(let window): MenuBarReadoutFormatter.windowName(window, modelName)
        case .highest: "Highest used"
        }
    }

    /// Each entry is checked on its own; nil when the value is not a dictionary.
    static func load(_ value: Any?) -> Selection? {
        guard let dictionary = value as? [String: Any] else { return nil }
        var selection = Selection()
        for (key, value) in dictionary {
            guard let limit = MenuBarLimit(rawValue: key), let value = value as? String else { continue }
            if value == "default" { selection.updateValue(nil, forKey: limit) }
            else if let rule = MenuBarShowUsage(rawValue: value) { selection.updateValue(rule, forKey: limit) }
        }
        return selection
    }

    static func storageValue(_ selection: Selection) -> [String: String] {
        Dictionary(uniqueKeysWithValues: selection.map { ($0.key.rawValue, $0.value?.rawValue ?? "default") })
    }

    /// Reads the pre-B43 `menuBarUsageItems` array. A wrong type or any unknown member means the
    /// default selection; an explicit empty array stays empty.
    static func migrate(_ value: Any?) -> Selection {
        guard let strings = value as? [String] else { return defaultSelection }
        let table: [String: MenuBarLimit] = [
            "codexFiveHour": MenuBarLimit(.codex, .window(.fiveHour)), "codexWeekly": MenuBarLimit(.codex, .window(.weekly)),
            "codex2FiveHour": MenuBarLimit(.codex2, .window(.fiveHour)), "codex2Weekly": MenuBarLimit(.codex2, .window(.weekly)),
            "claudeFiveHour": MenuBarLimit(.claude, .window(.fiveHour)), "claudeWeekly": MenuBarLimit(.claude, .window(.weekly)),
            "claudeOpusWeekly": MenuBarLimit(.claude, .window(.model("opus"))),
        ]
        var selection = Selection()
        for string in strings {
            if ["tightest", "tightestCodex", "tightestClaude"].contains(string) {
                selection.merge(allHighest) { old, _ in old }
            } else if let limit = table[string] {
                selection.updateValue(nil, forKey: limit)
            } else {
                return defaultSelection
            }
        }
        return selection
    }
}

public enum MenuBarShowUsage: String, CaseIterable, Sendable {
    case always
    case atLeast50
    case atLeast75
    case atLeast90
    case staleOrFailing

    public static let defaultValue = MenuBarShowUsage.always

    /// The raw percent a healthy value must reach; nil for Always and for the degradation filter.
    public var threshold: Double? {
        switch self {
        case .atLeast50: 50
        case .atLeast75: 75
        case .atLeast90: 90
        case .always, .staleOrFailing: nil
        }
    }

    public var label: String {
        switch self {
        case .always: "Always"
        case .atLeast50: "At 50% or more"
        case .atLeast75: "At 75% or more"
        case .atLeast90: "At 90% or more"
        case .staleOrFailing: "Only when out of date or failing"
        }
    }
}

/// With Highest used, which of the account's other limits also show (user decision 2026-10-27).
public enum MenuBarHighestAlso: String, CaseIterable, Sendable {
    case nothingElse
    case atLeast75
    case atLeast90

    public static let defaultValue = MenuBarHighestAlso.nothingElse

    /// The raw percent another limit must reach; nil for No.
    public var threshold: Double? {
        switch self {
        case .nothingElse: nil
        case .atLeast75: 75
        case .atLeast90: 90
        }
    }

    public var label: String {
        switch self {
        case .nothingElse: "No"
        case .atLeast75: "At 75% or more"
        case .atLeast90: "At 90% or more"
        }
    }
}

public enum MenuBarLabelStyle: String, CaseIterable, Sendable {
    case marksAndTags
    case plainText

    public static let defaultValue = MenuBarLabelStyle.marksAndTags

    public var label: String {
        switch self {
        case .marksAndTags: "Logos"
        case .plainText: "Text"
        }
    }
}

public enum MenuBarWaitingCount: String, CaseIterable, Sendable {
    case off
    case whenTwoOrMore

    public static let defaultValue = MenuBarWaitingCount.whenTwoOrMore

    public var label: String {
        switch self {
        case .off: "Off"
        case .whenTwoOrMore: "When 2+"
        }
    }
}

public enum MenuBarCodexMarker: String, CaseIterable, Sendable {
    case `subscript`, badge
    public static let defaultValue = Self.subscript
    public var label: String { self == .subscript ? "Below logo" : "In corner" }
}

/// The small marker drawn with an account's logo (B49 Phase 4b). Default keeps today's look:
/// Codex 1 → "1", Codex 2 → "2", Claude → none, Claude 2 → "2". Visual only: tooltips and
/// VoiceOver keep the account name.
public enum MenuBarAccountBadge: Hashable, Sendable {
    case `default`
    case none
    /// One or two letters or digits.
    case text(String)
    /// Any SF Symbol this macOS resolves; `symbols` are the quick picks.
    case symbol(String)

    public static let symbols = [
        "star.fill", "bolt.fill", "briefcase.fill", "house.fill", "person.fill", "circle.fill", "heart.fill", "leaf.fill",
    ]

    /// A quick pick, or any name `NSImage(systemSymbolName:)` resolves here.
    public static func isValidSymbol(_ name: String) -> Bool {
        symbols.contains(name) || SymbolCatalog.isValidName(name)
    }

    /// Letters and digits only, at most two characters; nil when nothing is left.
    public static func normalizedText(_ raw: String) -> String? {
        let kept = String(raw.filter { $0.isLetter || $0.isNumber }.prefix(2))
        return kept.isEmpty ? nil : kept
    }

    /// `none`, `text:<chars>` or `symbol:<name>`; nil for Default (no entry is stored).
    public var storageValue: String? {
        switch self {
        case .default: nil
        case .none: "none"
        case .text(let text): "text:\(text)"
        case .symbol(let name): "symbol:\(name)"
        }
    }

    /// Anything invalid is Default.
    public init(storageValue: String?) {
        guard let value = storageValue else { self = .default; return }
        if value == "none" { self = .none; return }
        if value.hasPrefix("text:") {
            let raw = String(value.dropFirst(5))
            if let text = Self.normalizedText(raw), text == raw { self = .text(text); return }
        } else if value.hasPrefix("symbol:") {
            let name = String(value.dropFirst(7))
            if Self.isValidSymbol(name) { self = .symbol(name); return }
        }
        self = .default
    }

    static func load(_ value: Any?) -> [AccountRef: MenuBarAccountBadge] {
        guard let dictionary = value as? [String: Any] else { return [:] }
        var badges: [AccountRef: MenuBarAccountBadge] = [:]
        for (key, value) in dictionary {
            guard let account = AccountRef(rawValue: key) else { continue }
            let badge = MenuBarAccountBadge(storageValue: value as? String)
            if badge != .default { badges[account] = badge }
        }
        return badges
    }

    static func storageValue(_ badges: [AccountRef: MenuBarAccountBadge]) -> [String: String]? {
        let entries = badges.compactMap { key, badge in badge.storageValue.map { (key.rawValue, $0) } }
        return entries.isEmpty ? nil : Dictionary(uniqueKeysWithValues: entries)
    }

    /// Today's fixed tags.
    public static func defaultTag(_ account: AccountRef) -> String? {
        switch account {
        case .codex: "1"
        case .codex2: "2"
        case .claude, .antigravity, .devin: nil
        case .claude2: "2"
        }
    }
}

public enum MenuBarWindowNames: String, CaseIterable, Sendable {
    case whenAmbiguous, never
    public var label: String {
        self == .whenAmbiguous ? "Logo only, name when ambiguous" : "Logo only"
    }
}

public struct MenuBarPreferences: Equatable, Sendable {
    public var mode: MenuBarMode
    public var limits: MenuBarLimit.Selection
    /// The default rule for every ticked limit without its own.
    public var showUsage: MenuBarShowUsage
    public var hideFullLimits: Bool
    public var labels: MenuBarLabelStyle
    public var windowNames: MenuBarWindowNames
    public var codexMarker: MenuBarCodexMarker
    public var waitingCount: MenuBarWaitingCount
    /// Accounts without an entry use Default.
    public var badges: [AccountRef: MenuBarAccountBadge]
    public var fiveHourMarker: Bool
    public var weeklyMarker: Bool
    public var markerPosition: MenuBarMarkerPosition
    public var markerScope: MenuBarMarkerScope
    public var highestAlso: MenuBarHighestAlso

    public init(
        mode: MenuBarMode = .defaultValue,
        limits: MenuBarLimit.Selection = MenuBarLimit.defaultSelection,
        showUsage: MenuBarShowUsage = .defaultValue,
        hideFullLimits: Bool = false,
        labels: MenuBarLabelStyle = .defaultValue,
        windowNames: MenuBarWindowNames = .whenAmbiguous,
        waitingCount: MenuBarWaitingCount = .defaultValue,
        codexMarker: MenuBarCodexMarker = .defaultValue,
        badges: [AccountRef: MenuBarAccountBadge] = [:],
        fiveHourMarker: Bool = MenuBarLimitMarker.fiveHourDefault,
        weeklyMarker: Bool = MenuBarLimitMarker.weeklyDefault,
        markerPosition: MenuBarMarkerPosition = .defaultValue,
        markerScope: MenuBarMarkerScope = .defaultValue,
        highestAlso: MenuBarHighestAlso = .defaultValue
    ) {
        self.mode = mode
        self.limits = limits
        self.showUsage = showUsage
        self.hideFullLimits = hideFullLimits
        self.labels = labels
        self.windowNames = windowNames
        self.waitingCount = waitingCount
        self.codexMarker = codexMarker
        self.badges = badges
        self.fiveHourMarker = fiveHourMarker
        self.weeklyMarker = weeklyMarker
        self.markerPosition = markerPosition
        self.markerScope = markerScope
        self.highestAlso = highestAlso
    }

    public func rule(for limit: MenuBarLimit) -> MenuBarShowUsage { (limits[limit] ?? nil) ?? showUsage }
}

// MARK: - Sanitized input

/// T3 tracking health for the tooltip, without raw error text.
public enum MenuBarThreadHealth: Equatable, Sendable {
    case healthy
    case starting
    case notFound
    case lost(lastGood: Date?)
}

public struct MenuBarWindowInput: Equatable, Sendable {
    public var kind: MenuBarWindowKind
    /// Sanitized model display name for model windows; empty otherwise.
    public var name: String
    public var window: UsageWindow

    public init(kind: MenuBarWindowKind, name: String = "", window: UsageWindow) {
        self.kind = kind
        self.name = MenuBarText.sanitize(name)
        self.window = window
    }
}

/// One account as the readout sees it. Never carries an email, organization or account id.
public struct MenuBarAccountInput: Equatable, Sendable {
    public var account: AccountRef
    public var nickname: String?
    public var availability: UsageAvailability
    /// A fixed display message, never raw provider text.
    public var failure: String?
    public var isPaused: Bool
    public var previousAccount: Bool
    /// Whole-reading staleness from the store (cadence rule, failure or previous identity).
    public var accountStale: Bool
    public var age: TimeInterval?
    /// When the current reading arrived; nil when there is no reading.
    public var receivedAt: Date?
    public var isRefreshing: Bool
    public var source: String
    public var bankedResets: BankedResets?
    public var windows: [MenuBarWindowInput]
    /// Why a selected window is missing from a reading, in place of "not reported" (DV1).
    public var missingWindowReason: String?
    /// A completed read confirmed no usage file exists yet (DV1).
    public var noReading: Bool

    public init(
        account: AccountRef, nickname: String? = nil, availability: UsageAvailability = .present,
        failure: String? = nil, isPaused: Bool = false, previousAccount: Bool = false,
        accountStale: Bool = false, age: TimeInterval? = nil, receivedAt: Date? = nil,
        isRefreshing: Bool = false, source: String? = nil, windows: [MenuBarWindowInput] = [],
        bankedResets: BankedResets? = nil, missingWindowReason: String? = nil, noReading: Bool = false
    ) {
        self.account = account
        self.nickname = nickname
        self.availability = availability
        self.failure = failure
        self.isPaused = isPaused
        self.previousAccount = previousAccount
        self.accountStale = accountStale
        self.age = age
        self.receivedAt = receivedAt
        self.isRefreshing = isRefreshing
        self.source = source ?? account.provider.usageSource
        self.windows = windows
        self.bankedResets = bankedResets
        self.missingWindowReason = missingWindowReason
        self.noReading = noReading
    }

    var hasReading: Bool { receivedAt != nil }

    /// Failure, previous identity, pause or cadence staleness degrade every window.
    var isDegraded: Bool { failure != nil || previousAccount || isPaused || accountStale }

    func window(_ kind: MenuBarWindowKind) -> MenuBarWindowInput? { windows.first { $0.kind == kind } }

    /// A window retained from an earlier reading is older than the reading itself.
    func isRetained(_ window: MenuBarWindowInput) -> Bool {
        guard let receivedAt else { return false }
        return window.window.observedAt < receivedAt
    }

    enum Phase { case notSetUp, checking, awaiting, noReading, failedNoData, hasData }

    var phase: Phase {
        if availability == .notSetUp { return .notSetUp }
        if hasReading { return .hasData }
        if availability == .checking { return .checking }
        if failure != nil || isPaused { return .failedNoData }
        if noReading && !isRefreshing { return .noReading }
        return .awaiting
    }
}

/// The keep-awake state for the tooltip header.
public enum MenuBarAwake: Equatable, Sendable {
    case keeping
    case notKeeping
    /// The power assertion failed; its fixed display line.
    case failed(String)
}

public struct MenuBarInput: Equatable, Sendable {
    public var aggregate: AggregateState
    public var counts: AttentionCounts
    public var health: MenuBarThreadHealth
    /// Nil leaves the awake state out of the tooltip.
    public var awake: MenuBarAwake?
    public var codex: MenuBarAccountInput
    public var codex2: MenuBarAccountInput
    public var claude: MenuBarAccountInput
    /// The optional second Claude account; not set up (omitted) unless its setting is on.
    public var claude2: MenuBarAccountInput
    public var antigravity: MenuBarAccountInput
    public var devin: MenuBarAccountInput
    public var preferences: MenuBarPreferences
    public var now: Date

    public init(
        aggregate: AggregateState, counts: AttentionCounts, health: MenuBarThreadHealth = .healthy,
        awake: MenuBarAwake? = nil, codex: MenuBarAccountInput, codex2: MenuBarAccountInput,
        claude: MenuBarAccountInput, claude2: MenuBarAccountInput? = nil, antigravity: MenuBarAccountInput? = nil,
        devin: MenuBarAccountInput? = nil, preferences: MenuBarPreferences, now: Date
    ) {
        self.aggregate = aggregate
        self.counts = counts
        self.health = health
        self.awake = awake
        self.codex = codex
        self.codex2 = codex2
        self.claude = claude
        self.claude2 = claude2 ?? MenuBarAccountInput(account: .claude2, availability: .notSetUp)
        self.antigravity = antigravity ?? MenuBarAccountInput(account: .antigravity, availability: .notSetUp)
        self.devin = devin ?? MenuBarAccountInput(account: .devin, availability: .notSetUp)
        self.preferences = preferences
        self.now = now
    }

    func account(_ ref: AccountRef) -> MenuBarAccountInput {
        switch ref {
        case .codex: codex
        case .codex2: codex2
        case .claude: claude
        case .claude2: claude2
        case .antigravity: antigravity
        case .devin: devin
        }
    }
}

// MARK: - Output

/// One inline usage item. Natural width with a two-digit numeric reservation; freshness
/// never changes geometry. Semantic limit names stay independent of optional drawn names.
public struct MenuBarSlot: Equatable, Sendable {
    public enum Identity: Hashable, Sendable {
        case window(AccountRef, MenuBarWindowKind)
        /// A combined item with no number and a failing source.
        case provider(MenuBarProvider)
    }

    /// Layout role; only a resolved modelName reserves drawn name width.
    public enum WindowField: Int, Comparable, Sendable {
        case compact
        case short
        case model

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public var identity: Identity
    public var selections: [MenuBarLimit]
    public var provider: MenuBarProvider
    /// Marks + tags account tag: "1" or "2" for Codex accounts, "2" for Claude 2; nil for Claude
    /// and provider dashes.
    public var tag: String?
    /// A badge symbol drawn where the tag would be; nil unless the account's badge is a symbol.
    public var tagSymbol: String? = nil
    /// Plain text account label: the raw id, or the provider for a provider dash.
    public var accountText: String
    /// Sanitized model name for a model window; drawn in a bounded field.
    public var modelName: String?
    /// Full semantic name, independent of the optionally drawn short name.
    public var limitLabel: String? = nil
    /// "81%", "999+%", "!" or "…".
    public var valueText: String
    /// Unrounded percent; nil for a nonnumeric state.
    public var percent: Double?
    public var degraded: Bool
    public var windowField: WindowField
    /// Why Highest used put this slot here: its winner, or another limit added by Also show others.
    public enum HighestRole: Int, Comparable, Sendable {
        case other, winner
        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }
    /// Nil when only explicit selections show this slot.
    public var highestRole: HighestRole? = nil
    public var durationMinutes: Int? = nil

    /// Duration markers remain independent of optional model/bucket name text.
    /// A "!" has no reading, so it has no marker; nor does a Highest used "…", which stands
    /// for the whole account rather than one limit.
    public var markKind: MenuBarWindowKind? {
        guard valueText != "!", case .window(_, let kind) = identity else { return nil }
        if valueText == "…", !selections.contains(where: { $0.kind != .highest }) { return nil }
        switch kind {
        case .fiveHour: return .fiveHour
        case .weekly, .model: return .weekly
        case .bucket: return durationMinutes == 300 ? .fiveHour : durationMinutes == 10_080 ? .weekly : nil
        }
    }
}

/// Why the bar shows no usage limits, for the Settings help (UI5).
public enum MenuBarHiddenReason: Equatable, Sendable {
    /// Menu bar shows is Agent status.
    case statusMode
    /// No limit is selected.
    case noneSelected
    /// Selected limits are below their Show usage percentage.
    case belowThreshold
    /// Selected limits are fresh, and their rule shows them only when out of date or failing.
    case onlyWhenStaleOrFailing
    /// Selected limits are not reported, or their accounts are not set up.
    case notReported
}

public struct MenuBarPresentation: Equatable, Sendable {
    public var aggregate: AggregateState
    public var symbolName: String
    /// Waiting badge text ("2"…"99", "99+"); nil when not shown.
    public var count: String?
    public var slots: [MenuBarSlot]
    public var labels: MenuBarLabelStyle
    public var codexMarker: MenuBarCodexMarker = .subscript
    public var fiveHourMarker: Bool = MenuBarLimitMarker.fiveHourDefault
    public var weeklyMarker: Bool = MenuBarLimitMarker.weeklyDefault
    public var markerPosition: MenuBarMarkerPosition = .defaultValue
    public var markerScope: MenuBarMarkerScope = .defaultValue
    public var ownRuleLimits: Set<MenuBarLimit> = []
    public var showsStatus: Bool = true
    /// False when the icon only stands in because no usage limits are visible.
    public var statusIsLive: Bool = true
    /// Why no usage limits are visible; nil while some are.
    public var hiddenReason: MenuBarHiddenReason? = nil
    public var tooltip: String
    public var accessibilityValue: String

    public func limitMarker(for slot: MenuBarSlot) -> MenuBarLimitMarker? {
        if markerScope == .ownRule, !slot.selections.contains(where: ownRuleLimits.contains) { return nil }
        return switch slot.markKind {
        case .fiveHour? where fiveHourMarker: .fiveHour
        case .weekly? where weeklyMarker: .weekly
        default: nil
        }
    }

    public static let accessibilityLabel = "Vigil"
    public static let accessibilityHint = "Click to open panel; right-click for controls."
}

// MARK: - Resolution

public enum MenuBarText {
    /// Control characters and newlines become spaces, runs of whitespace collapse, and the
    /// result is clipped. Used for provider-supplied model names and versions.
    public static func sanitize(_ text: String, maxLength: Int = 40) -> String {
        AntigravityBucketPresentation.sanitize(text, maxLength: maxLength)
    }

    /// Integer percent used, bounded to `999+%` for display only.
    public static func percent(_ value: Double) -> String {
        let rounded = value.rounded()
        return rounded > 999 ? "999+%" : String(format: "%.0f%%", rounded)
    }

    /// Waiting badge: literal up to 99, then `99+`.
    public static func count(_ value: Int) -> String { value > 99 ? "99+" : "\(value)" }
}

/// Pure resolution of the status item's glyph, badge, inline usage slots and tooltip. No
/// defaults, AppKit, clocks, stores or I/O: everything comes from `MenuBarInput`.
public enum MenuBarReadoutFormatter {
    public static func symbolName(for state: AggregateState) -> String { state.systemSymbolName }

    public static func resolve(_ input: MenuBarInput) -> MenuBarPresentation {
        let preferences = input.preferences
        let resolutions = preferences.limits.keys.sorted().flatMap { resolveSelection($0, input) }

        var slots: [MenuBarSlot] = []
        if preferences.mode != .status {
            for resolution in resolutions {
                // A merged slot shows when any of its limits' rules says show.
                guard let slot = resolution.slot, isShown(slot, preferences.rule(for: resolution.item)) else { continue }
                if let index = slots.firstIndex(where: { $0.identity == slot.identity }) {
                    slots[index].selections += slot.selections
                    slots[index].degraded = slots[index].degraded || slot.degraded
                    slots[index].windowField = max(slots[index].windowField, slot.windowField)
                    slots[index].highestRole = [slots[index].highestRole, slot.highestRole].compactMap { $0 }.max()
                } else {
                    slots.append(slot)
                }
            }
        }

        slots.sort { a, b in
            func rank(_ slot: MenuBarSlot) -> Int {
                let last = AccountRef.allCases.count
                if case .window(let account, _) = slot.identity { return AccountRef.allCases.firstIndex(of: account) ?? last }
                return last
            }
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            let highestA = a.selections.first?.kind == .highest, highestB = b.selections.first?.kind == .highest
            if highestA != highestB { return !highestA }
            // Within an account: 5-hour, weekly, then models by id.
            if case .window(_, let kindA) = a.identity, case .window(_, let kindB) = b.identity { return kindA < kindB }
            return false
        }
        // Resolve names after membership, merging and rules; account badges distinguish slots.
        let ownRules = Set(preferences.limits.compactMap { $0.value == nil ? nil : $0.key })
        func effectiveMarker(_ slot: MenuBarSlot) -> MenuBarWindowKind? {
            if preferences.markerScope == .ownRule,
               !slot.selections.contains(where: ownRules.contains) { return nil }
            switch slot.markKind {
            case .fiveHour? where preferences.fiveHourMarker: return .fiveHour
            case .weekly? where preferences.weeklyMarker: return .weekly
            default: return nil
            }
        }
        let resolvedSlots = slots
        for index in slots.indices {
            guard case .window(let account, let kind) = slots[index].identity else { continue }
            let named: Bool
            switch kind { case .model, .bucket: named = true; default: named = false }
            guard named else { continue }
            let ambiguous = resolvedSlots.indices.contains { other in
                guard other != index, case .window(let otherAccount, _) = resolvedSlots[other].identity else { return false }
                return account == otherAccount && effectiveMarker(slots[index]) == effectiveMarker(resolvedSlots[other])
            }
            slots[index].modelName = preferences.windowNames == .whenAmbiguous && ambiguous ? shortName(kind, label: slots[index].limitLabel) : nil
        }
        // Both also shows "?" when agent tracking is lost, as Agent status does.
        let active = input.aggregate == .working || input.aggregate == .waiting || input.aggregate == .unknown
        let liveStatus = preferences.mode == .status || (preferences.mode == .both && active)
        let showsStatus = liveStatus || slots.isEmpty
        var count: String?
        if liveStatus, preferences.waitingCount == .whenTwoOrMore, input.aggregate == .waiting, input.counts.waiting >= 2 {
            count = MenuBarText.count(input.counts.waiting)
        }

        var hiddenReason: MenuBarHiddenReason?
        if slots.isEmpty {
            let hidden = resolutions.compactMap { resolution -> MenuBarShowUsage? in
                let rule = preferences.rule(for: resolution.item)
                guard let slot = resolution.slot, !isShown(slot, rule) else { return nil }
                return rule
            }
            hiddenReason = if preferences.mode == .status { .statusMode }
                else if preferences.limits.isEmpty { .noneSelected }
                else if hidden.contains(.staleOrFailing) { .onlyWhenStaleOrFailing }
                else if !hidden.isEmpty { .belowThreshold }
                else { .notReported }
        }
        let tooltip = tooltipLines(input, slots: slots, resolutions: resolutions)
        return MenuBarPresentation(
            aggregate: input.aggregate,
            symbolName: symbolName(for: liveStatus ? input.aggregate : .idle),
            count: count,
            slots: slots,
            labels: preferences.labels,
            codexMarker: preferences.codexMarker,
            fiveHourMarker: preferences.fiveHourMarker,
            weeklyMarker: preferences.weeklyMarker,
            markerPosition: preferences.markerPosition,
            markerScope: preferences.markerScope,
            ownRuleLimits: Set(preferences.limits.compactMap { $0.value == nil ? nil : $0.key }),
            showsStatus: showsStatus,
            statusIsLive: liveStatus,
            hiddenReason: hiddenReason,
            tooltip: tooltip.joined(separator: "\n"),
            accessibilityValue: tooltip.joined(separator: ". ")
        )
    }

    /// Always shows every slot; thresholds use the raw percent or degradation; the last mode
    /// shows degradation only. Dash slots are degraded.
    static func isShown(_ slot: MenuBarSlot, _ condition: MenuBarShowUsage) -> Bool {
        if slot.percent == nil { return true }
        switch condition {
        case .always: return true
        case .staleOrFailing: return slot.degraded
        case .atLeast50, .atLeast75, .atLeast90:
            guard let threshold = condition.threshold else { return true }
            return slot.degraded || (slot.percent ?? 0) >= threshold
        }
    }

    struct Resolution {
        let item: MenuBarLimit
        let slot: MenuBarSlot?
        /// Fixed words for why the value is unavailable or missing; nil when it reads normally.
        var reason: String? = nil
        /// Highest used only: the account's limits it could not compare.
        var coverage: String? = nil
    }

    private struct Candidate {
        let account: MenuBarAccountInput
        let input: MenuBarWindowInput
        let percent: Double
        let degraded: Bool
    }

    static func validPercent(_ window: UsageWindow) -> Double? {
        let value = window.usedPercent
        return value.isFinite && value >= 0 ? value : nil
    }

    private static func resolveSelection(_ item: MenuBarLimit, _ input: MenuBarInput) -> [Resolution] {
        let account = input.account(item.account)
        switch item.kind {
        case .window(let kind):
            return [resolveExplicit(item, account: account, kind: kind, input: input)]
        case .highest:
            guard account.phase != .notSetUp else { return [] }
            return [resolveHighestUsed(item, account: account, input: input)] + resolveHighestAlso(item, account: account, input: input)
        }
    }

    private static func resolveExplicit(
        _ item: MenuBarLimit, account: MenuBarAccountInput, kind: MenuBarWindowKind, input: MenuBarInput
    ) -> Resolution {
        let field: MenuBarSlot.WindowField = if kind == .fiveHour { .compact } else if case .model = kind { .model } else if case .bucket = kind { .model } else { .short }
        switch account.phase {
        case .notSetUp, .noReading:
            return Resolution(item: item, slot: nil)
        case .checking, .awaiting:
            var slot = dashSlot(item, identity: .window(account.account, kind), account: account, field: field, input: input)
            slot.valueText = "…"
            return Resolution(item: item, slot: slot)
        case .failedNoData:
            let slot = dashSlot(item, identity: .window(account.account, kind), account: account, field: field, input: input)
            return Resolution(item: item, slot: slot, reason: reasonText([], account))
        case .hasData:
            guard let window = account.window(kind) else {
                if case .bucket = kind {
                    return Resolution(item: item, slot: dashSlot(item, identity: .window(account.account, kind), account: account, field: field, input: input), reason: reasonText(["not reported"], account))
                }
                return Resolution(item: item, slot: nil, reason: reasonText(["not reported"], account))
            }
            guard let percent = validPercent(window.window) else {
                let slot = dashSlot(item, identity: .window(account.account, kind), account: account, field: field, input: input)
                return Resolution(item: item, slot: slot, reason: reasonText(["invalid value"], account))
            }
            guard !hideFull(window, input: input) else { return Resolution(item: item, slot: nil) }
            let degraded = account.isDegraded || account.isRetained(window)
            let slot = numericSlot(item, account: account, window: window, percent: percent, degraded: degraded, field: field, input: input)
            return Resolution(item: item, slot: slot)
        }
    }

    private static func resolveHighestUsed(
        _ item: MenuBarLimit, account: MenuBarAccountInput, input: MenuBarInput
    ) -> Resolution {
        let field: MenuBarSlot.WindowField = .compact
        // Any gap makes coverage incomplete; only window gaps are named, because a degraded
        // account already reads "last known" with its reason.
        var incomplete = false
        var windowGaps: [String] = []
        var anyFailure = false
        switch account.phase {
        case .notSetUp, .noReading:
            break
        case .checking, .awaiting:
            incomplete = true
        case .failedNoData:
            anyFailure = true
            incomplete = true
        case .hasData:
            if account.isDegraded {
                anyFailure = anyFailure || account.failure != nil || account.previousAccount || account.isPaused
                incomplete = true
            }
            for window in account.windows {
                let label = tooltipLimit(window.kind, name: window.name)
                guard validPercent(window.window) != nil else {
                    anyFailure = true
                    windowGaps.append("\(label) invalid value")
                    continue
                }
                let retained = account.isRetained(window)
                if retained, !account.isDegraded { windowGaps.append("\(label) retained") }
            }
        }
        incomplete = incomplete || !windowGaps.isEmpty

        guard let winner = highestUsedCandidate(account, input: input) else {
            if anyFailure {
                let slot = MenuBarSlot(
                    identity: .window(account.account, .fiveHour),
                    selections: [item], provider: account.account.provider,
                    tag: tag(account.account, input), tagSymbol: tagSymbol(account.account, input),
                    accountText: account.account.defaultName,
                    modelName: nil, valueText: "!",
                    percent: nil, degraded: true, windowField: field, highestRole: .winner
                )
                return Resolution(item: item, slot: slot, reason: reasonText(windowGaps.isEmpty ? [] : ["invalid value"], account))
            }
            if incomplete {
                var slot = dashSlot(item, identity: .window(account.account, .fiveHour),
                                    account: account, field: field, input: input)
                slot.valueText = "…"
                slot.highestRole = .winner
                return Resolution(item: item, slot: slot)
            }
            return Resolution(item: item, slot: nil, reason: "no usage reported")
        }
        let degraded = incomplete || winner.degraded
        var slot = numericSlot(item, account: winner.account, window: winner.input, percent: winner.percent,
                               degraded: degraded, field: field, input: input)
        slot.highestRole = .winner
        return Resolution(item: item, slot: slot, coverage: windowGaps.isEmpty ? nil : windowGaps.joined(separator: ", "))
    }

    /// The account's other limits at or above "Also show others"; each is its own slot.
    private static func resolveHighestAlso(
        _ item: MenuBarLimit, account: MenuBarAccountInput, input: MenuBarInput
    ) -> [Resolution] {
        guard let threshold = input.preferences.highestAlso.threshold,
              let winner = highestUsedCandidate(account, input: input) else { return [] }
        return account.windows.compactMap { window -> Resolution? in
            guard !hideFull(window, input: input), window.kind != winner.input.kind, let percent = validPercent(window.window), percent >= threshold else { return nil }
            let degraded = account.isDegraded || account.isRetained(window)
            var slot = numericSlot(item, account: account, window: window, percent: percent,
                                   degraded: degraded, field: .compact, input: input)
            slot.highestRole = .other
            return Resolution(item: item, slot: slot)
        }
    }

    /// The panel and bar use the same eligible windows and tie order.
    public static func highestUsed(_ account: MenuBarAccountInput) -> (kind: MenuBarWindowKind, name: String, percent: Double)? {
        guard let winner = highestUsedCandidate(account) else { return nil }
        return (winner.input.kind, windowName(winner.input.kind, winner.input.name), winner.percent)
    }

    private static func hideFull(_ window: MenuBarWindowInput, input: MenuBarInput) -> Bool {
        input.preferences.hideFullLimits && (validPercent(window.window) ?? -1) >= 100
            && (window.window.resetsAt.map { $0 > input.now } ?? false)
    }

    private static func highestUsedCandidate(_ account: MenuBarAccountInput, input: MenuBarInput? = nil) -> Candidate? {
        guard account.phase == .hasData else { return nil }
        return account.windows.compactMap { window -> Candidate? in
            guard let percent = validPercent(window.window), input.map({ !hideFull(window, input: $0) }) ?? true else { return nil }
            return Candidate(account: account, input: window, percent: percent,
                             degraded: account.isDegraded || account.isRetained(window))
        }.min(by: isTighter)
    }

    /// Highest percent; ties prefer fresh, then codex before codex2, then window order.
    private static func isTighter(_ a: Candidate, _ b: Candidate) -> Bool {
        if a.percent != b.percent { return a.percent > b.percent }
        if a.degraded != b.degraded { return !a.degraded }
        let order = AccountRef.allCases
        let ai = order.firstIndex(of: a.account.account) ?? 0, bi = order.firstIndex(of: b.account.account) ?? 0
        if ai != bi { return ai < bi }
        return a.input.kind < b.input.kind
    }

    private static func numericSlot(
        _ item: MenuBarLimit, account: MenuBarAccountInput, window: MenuBarWindowInput, percent: Double,
        degraded: Bool, field: MenuBarSlot.WindowField, input: MenuBarInput
    ) -> MenuBarSlot {
        let modelName: String?
        switch window.kind {
        case .model: modelName = field == .compact ? nil : (window.name.isEmpty ? "Model" : window.name)
        case .bucket: modelName = field == .compact ? nil : (window.name.isEmpty ? "Limit" : window.name)
        case .fiveHour, .weekly: modelName = nil
        }
        return MenuBarSlot(
            identity: .window(account.account, window.kind), selections: [item],
            provider: account.account.provider, tag: tag(account.account, input),
            tagSymbol: tagSymbol(account.account, input), accountText: account.account.defaultName, modelName: modelName,
            limitLabel: MenuBarText.sanitize(window.name), valueText: MenuBarText.percent(percent), percent: percent, degraded: degraded, windowField: field, durationMinutes: window.window.durationMinutes
        )
    }

    private static func dashSlot(
        _ item: MenuBarLimit, identity: MenuBarSlot.Identity, account: MenuBarAccountInput,
        field: MenuBarSlot.WindowField, input: MenuBarInput
    ) -> MenuBarSlot {
        var semanticName: String?
        if case .window(_, let kind) = identity {
            semanticName = account.window(kind)?.name
            if semanticName?.isEmpty != false {
                switch kind {
                case .model(let id): semanticName = id.capitalized
                case .bucket(let id): semanticName = AntigravityBucketPresentation.displayName(id: id, name: "", groupName: "", description: "", rawWindow: "")
                default: break
                }
            }
        }
        return MenuBarSlot(
            identity: identity, selections: [item], provider: account.account.provider,
            tag: tag(account.account, input), tagSymbol: tagSymbol(account.account, input), accountText: account.account.defaultName, modelName: nil,
            limitLabel: semanticName.map { MenuBarText.sanitize($0) }, valueText: "!", percent: nil, degraded: true, windowField: field
        )
    }

    private static func shortName(_ kind: MenuBarWindowKind, label: String?) -> String {
        let label = MenuBarText.sanitize(label ?? "")
        switch kind {
        case .model(let id): return label.isEmpty ? id.capitalized : label
        case .bucket(let id):
            let family = label.components(separatedBy: " · ").first ?? label
            if family == "Claude & GPT" { return "C&G" }
            if !family.isEmpty { return family }
            return AntigravityBucketPresentation.group(id: id).title
        default: return label
        }
    }

    private static func tag(_ account: AccountRef, _ input: MenuBarInput) -> String? {
        switch input.preferences.badges[account] ?? .default {
        case .default: MenuBarAccountBadge.defaultTag(account)
        case .text(let text): text
        case .none, .symbol: nil
        }
    }

    private static func tagSymbol(_ account: AccountRef, _ input: MenuBarInput) -> String? {
        if case .symbol(let name) = input.preferences.badges[account] { return name }
        return nil
    }

    // MARK: Tooltip

    /// Short account names for the tooltip: the nickname label when one is set, otherwise the
    /// menu bar name ("Codex 1"). Accounts that would print the same name use their menu bar
    /// names instead, which are unique.
    static func tooltipNames(_ input: MenuBarInput) -> [AccountRef: String] {
        var names: [AccountRef: String] = [:]
        for ref in AccountRef.allCases {
            let nickname = input.account(ref).nickname
            names[ref] = nickname.flatMap(AccountNickname.normalize) == nil
                ? ref.title : AccountNickname.displayLabel(for: ref, nickname: nickname)
        }
        let shown = AccountRef.allCases.filter { input.account($0).phase != .notSetUp }
        while true {
            let groups = Dictionary(grouping: shown) { (names[$0] ?? $0.title).lowercased() }
            let clashing = groups.values.filter { $0.count > 1 }.joined().filter { names[$0] != $0.title }
            if clashing.isEmpty { return names }
            for ref in clashing { names[ref] = ref.title }
        }
    }

    static func accountHeading(_ account: MenuBarAccountInput) -> String {
        AccountNickname.displayLabel(for: account.account, nickname: account.nickname)
    }

    static func windowName(_ kind: MenuBarWindowKind, _ name: String?) -> String {
        switch kind {
        case .fiveHour: "5-hour"
        case .weekly: "Weekly"
        case .model(let id):
            "\(name.flatMap { $0.isEmpty ? nil : $0 } ?? id.capitalized) weekly"
        case .bucket(let id): name.flatMap { $0.isEmpty ? nil : $0 } ?? AntigravityBucketPresentation.displayName(id: id, name: "", groupName: "", description: "", rawWindow: "")
        }
    }

    /// The tooltip's short limit name: "5h", "weekly", "Fable weekly", "Argon weekly".
    static func tooltipLimit(_ kind: MenuBarWindowKind, name: String?) -> String {
        switch kind {
        case .fiveHour: return "5h"
        case .weekly: return "weekly"
        case .model: return windowName(kind, name)
        case .bucket:
            return windowName(kind, name)
                .replacingOccurrences(of: " · 5 hours", with: " 5h")
                .replacingOccurrences(of: " · Window unknown", with: " (window unknown)")
                .replacingOccurrences(of: " · ", with: " ")
        }
    }

    /// Why an account's data is degraded, in fixed words.
    private static func notes(_ account: MenuBarAccountInput) -> [String] {
        var notes: [String] = []
        if account.previousAccount { notes.append("previous account’s data") }
        if account.isPaused { notes.append("paused after unexpected activity") }
        if let failure = account.failure { notes.append(failure) }
        if notes.isEmpty, account.accountStale, account.hasReading { notes.append("stale") }
        return notes
    }

    /// The percent to one decimal, without a trailing ".0" (99.96 reads 100, not 100.0), so a
    /// hidden 74.9 never reads as the 75 it is hidden below.
    private static func exactPercent(_ percent: Double) -> String {
        let tenth = (percent * 10).rounded() / 10
        return String(format: tenth.rounded() == tenth ? "%.0f" : "%.1f", tenth)
    }

    /// The given words, then the account's notes; nil when there are none.
    private static func reasonText(_ words: [String], _ account: MenuBarAccountInput) -> String? {
        let all = words + notes(account)
        return all.isEmpty ? nil : all.joined(separator: ", ")
    }

    /// "weekly last known 93% · 18m ago · Probe timed out", or "weekly 93%" when current.
    private static func valueText(
        _ limit: String, _ account: MenuBarAccountInput, _ window: MenuBarWindowInput, percent: Double, now: Date
    ) -> [String] {
        // Whole percent like the bar, but never clipped to 999+%.
        let value = String(format: "%.0f%%", percent.rounded())
        guard account.isDegraded || account.isRetained(window) else {
            return ["\(limit) \(value)"] + (devinAge(account).map { [$0] } ?? [])
        }
        var reasons = account.isRetained(window) ? ["retained"] : []
        reasons += notes(account)
        if reasons.isEmpty { reasons.append("stale") }
        return ["\(limit) last known \(value)", "\(UsageFormat.age(window.window.age(at: now))) ago",
                reasons.joined(separator: ", ")]
    }

    private static func devinAge(_ account: MenuBarAccountInput) -> String? {
        account.account == .devin ? account.age.map { "\(UsageFormat.age($0)) ago" } : nil
    }

    /// One line per drawn slot, left to right, then problem lines only (2026-11-05).
    private static func tooltipLines(_ input: MenuBarInput, slots: [MenuBarSlot], resolutions: [Resolution]) -> [String] {
        var header = "Vigil · \(threadSummary(input))"
        if input.awake == .keeping { header += " · keeping awake" }
        var lines = [header]
        if case .failed(let line)? = input.awake { lines.append(line) }
        let names = tooltipNames(input)
        func name(_ ref: AccountRef) -> String { names[ref] ?? ref.title }
        let usageOn = input.preferences.mode != .status

        for slot in slots {
            let matching = resolutions.filter { $0.slot?.identity == slot.identity }
            guard case .window(let ref, let kind) = slot.identity else {
                lines.append("\(slot.provider.displayName) · unavailable")
                continue
            }
            let account = input.account(ref)
            let reason = matching.compactMap(\.reason).first
            // A Highest used placeholder stands for the whole account, not one limit.
            if slot.percent == nil, !slot.selections.contains(where: { $0.kind != .highest }) {
                lines.append(slot.valueText == "…" ? "\(name(ref)) · reading"
                             : "\(name(ref)) · unavailable" + (reason.map { " · \($0)" } ?? ""))
                continue
            }
            let winner = slot.highestRole == .winner
            let window = account.window(kind)
            let limit = (winner ? "highest: " : "") + tooltipLimit(kind, name: window?.name ?? slot.limitLabel)
            var parts: [String]
            if let window, let percent = slot.percent {
                parts = valueText(limit, account, window, percent: percent, now: input.now)
            } else if slot.valueText == "…" {
                parts = ["\(limit) reading"]
            } else {
                parts = ["\(limit) unavailable"] + (reason.map { [$0] } ?? [])
            }
            if winner, let gaps = matching.compactMap(\.coverage).first { parts.append("coverage incomplete: \(gaps)") }
            lines.append("\(name(ref)) · " + parts.joined(separator: " · "))
        }
        if slots.isEmpty, usageOn {
            lines.append("No limits in the menu bar · click for limits")
        } else if !usageOn, resolutions.contains(where: { $0.slot != nil }) {
            // Only when Status mode is the reason: accounts that are off resolve no slot.
            lines.append("Menu bar usage off (Status) · click for limits")
        }

        let drawn = Set(slots.compactMap { slot -> AccountRef? in
            if case .window(let ref, _) = slot.identity { return ref }
            return nil
        })
        let drawnIdentities = Set(slots.map(\.identity))
        for ref in AccountRef.allCases {
            let account = input.account(ref)
            guard account.phase != .notSetUp else { continue }
            var problems: [String] = []
            var hidden: [MenuBarSlot.Identity] = []
            var explained = false
            let age = devinAge(account).map { " · \($0)" } ?? ""
            for resolution in resolutions where usageOn && resolution.item.account == ref {
                let rule = input.preferences.rule(for: resolution.item)
                if let slot = resolution.slot {
                    // One line per hidden window, even when a tick and Highest used both hide it.
                    guard !drawnIdentities.contains(slot.identity), !hidden.contains(slot.identity), let percent = slot.percent,
                          !isShown(slot, rule), let threshold = rule.threshold,
                          case .window(_, let kind) = slot.identity else { continue }
                    hidden.append(slot.identity)
                    let winner = resolutions.contains { $0.slot?.identity == slot.identity && $0.slot?.highestRole == .winner }
                    let limit = (winner ? "highest: " : "") + tooltipLimit(kind, name: account.window(kind)?.name)
                    problems.append("\(name(ref)) · \(limit) hidden below \(Int(threshold))% (now \(exactPercent(percent))%)\(age)")
                } else if account.phase == .hasData {
                    switch resolution.item.kind {
                    case .window(let kind):
                        guard account.window(kind) == nil else { continue }
                        let note = kind == .fiveHour ? " (weekly not substituted)" : ""
                        let missing = "\(tooltipLimit(kind, name: nil)) not reported\(note)"
                        if ref == .devin || account.missingWindowReason != nil {
                            let reason = account.missingWindowReason ?? missing
                            let failure = account.failure.map { " · \($0)" } ?? ""
                            problems.append("\(name(ref)) · \(reason)\(age)\(failure)")
                            explained = true
                            continue
                        }
                        problems.append("\(name(ref)) · \(missing)")
                    case .highest:
                        problems.append("\(name(ref)) · no usage reported")
                    }
                } else if account.phase == .noReading {
                    problems.append("\(name(ref)) · no usage yet")
                    explained = true
                }
            }
            if !drawn.contains(ref), !explained {
                if account.phase == .failedNoData {
                    problems.append("\(name(ref)) · unavailable" + (reasonText([], account).map { " · \($0)" } ?? ""))
                } else if account.phase == .hasData, account.isDegraded {
                    if let winner = highestUsedCandidate(account) {
                        let limit = tooltipLimit(winner.input.kind, name: winner.input.name)
                        problems.append("\(name(ref)) · " + valueText(limit, account, winner.input, percent: winner.percent, now: input.now)
                            .joined(separator: " · "))
                    } else if ref == .devin || account.missingWindowReason != nil {
                        let reason = account.missingWindowReason ?? "no usage reported"
                        let failure = account.failure.map { " · \($0)" } ?? ""
                        problems.append("\(name(ref)) · \(reason)\(age)\(failure)")
                    } else {
                        problems.append("\(name(ref)) · no usage reported" + (reasonText([], account).map { " · \($0)" } ?? ""))
                    }
                }
            }
            for problem in problems where !lines.contains(problem) { lines.append(problem) }
        }
        return lines
    }

    private static func threadSummary(_ input: MenuBarInput) -> String {
        switch input.health {
        case .healthy:
            return input.counts.headerText ?? "All quiet"
        case .starting:
            return "Reading T3…"
        case .notFound:
            return "T3 not found"
        case .lost(let lastGood):
            guard let lastGood else { return "T3 tracking lost" }
            return "T3 tracking lost; last good read \(UsageFormat.age(max(0, input.now.timeIntervalSince(lastGood)))) ago"
        }
    }
}
