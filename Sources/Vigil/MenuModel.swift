import AppKit
import Foundation

/// Option labels for settings and hold actions. The option lists
/// themselves are the stores' validated lists; only their words live here.
public enum MenuLabels {
    public static func seconds(_ interval: TimeInterval) -> String { "\(Int(interval)) s" }

    /// "5 min"; 3600 reads "1 hour" where round 14 lists it (Custom usage refresh).
    public static func minutes(_ interval: TimeInterval) -> String {
        interval == 3600 ? "1 hour" : "\(Int(interval / 60)) min"
    }

    public static func holdDuration(_ minutes: Int) -> String {
        let hours = minutes / 60, remainder = minutes % 60
        if hours == 0 { return "\(minutes) min" }
        return "\(hours) h" + (remainder == 0 ? "" : " \(remainder) min")
    }

    public static func every(_ interval: TimeInterval) -> String { "Every \(minutes(interval))" }

    public static func percent(_ value: Int) -> String { "\(value)%" }

    public static func lowBatteryMode(_ mode: LowBatteryMode) -> String {
        switch mode {
        case .off: "Off"
        case .lowPowerMode: "With Low Power Mode"
        case .onBattery: "On battery"
        case .below(let percent): "Below \(percent)%"
        }
    }
}

/// The right-now hold picker's choices.
public enum RightNowHold: Hashable, Sendable {
    case automatic
    case untilDismissed
    case untilLidOpens
    case timed(TimeInterval)
    /// The next time the clock reads this, so a time already past today means tomorrow.
    case untilClock(hour: Int, minute: Int)

    public var label: String { label(calendar: .current, locale: .current) }

    public func label(calendar: Calendar, locale: Locale) -> String {
        switch self {
        case .automatic: return "Automatic"
        case .untilDismissed: return "Until I dismiss"
        case .untilLidOpens: return "Until lid opens"
        case .timed(let interval): return "For \(Int(interval / 60)) min"
        case .untilClock(let hour, let minute):
            let time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: Date(timeIntervalSince1970: 0)) ?? .distantPast
            return "Until \(HoldMinutes.timeText(time, calendar: calendar, locale: locale))"
        }
    }

    public func hold(now: Date, calendar: Calendar = .current) -> KeepAwakeHold {
        switch self {
        case .automatic: .automatic
        case .untilDismissed: .untilDismissed
        case .untilLidOpens: .untilLidOpens
        case .timed(let interval): .until(now.addingTimeInterval(interval))
        case .untilClock(let hour, let minute):
            .until(calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: 0),
                                     matchingPolicy: .nextTime) ?? now)
        }
    }

    /// A saved preset: whole minutes ("30") or a 24-hour clock time ("10:30"). nil for the rest.
    public var stored: String? {
        switch self {
        case .timed(let interval): String(Int(interval / 60))
        case .untilClock(let hour, let minute): "\(hour):" + (minute < 10 ? "0" : "") + "\(minute)"
        default: nil
        }
    }

    public init?(stored: String) {
        let parts = stored.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
           (0...23).contains(hour), (0...59).contains(minute) {
            self = .untilClock(hour: hour, minute: minute)
        } else if let minutes = HoldMinutes.parse(stored) {
            self = .timed(TimeInterval(minutes) * 60)
        } else {
            return nil
        }
    }

    /// Menu order for presets: durations by length, then clock times by time of day.
    var presetOrder: Double {
        switch self {
        case .timed(let interval): interval
        case .untilClock(let hour, let minute): 1e9 + Double(hour * 60 + minute)
        default: -1
        }
    }
}

/// Shared validation for the panel's one-off Custom… row.
public enum HoldMinutes {
    public static let range = 1...1440
    public static let step = 15

    public static func parse(_ text: String) -> Int? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
              let minutes = Int(text), range.contains(minutes) else { return nil }
        return minutes
    }

    public static func hold(text: String, now: Date) -> KeepAwakeHold? {
        guard let minutes = parse(text) else { return nil }
        return RightNowHold.timed(TimeInterval(minutes) * 60).hold(now: now)
    }

    /// The stepper's next value: the next or previous multiple of 15 (from 0 when the entry is
    /// not valid), kept in 1–1440. So 1 steps up to 15, not 16.
    public static func stepped(_ text: String, up: Bool) -> Int {
        let value = parse(text) ?? 0
        let next = up ? (value / step + 1) * step : ((value - 1) / step) * step
        return min(range.upperBound, max(range.lowerBound, next))
    }

    /// "Until 17:05", or "Until tomorrow 09:30" when the hold ends on a later day.
    public static func endText(minutes: Int, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        untilText(now.addingTimeInterval(TimeInterval(minutes) * 60), now: now, calendar: calendar, locale: locale)
    }

    public static func untilText(_ end: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let time = timeText(end, calendar: calendar, locale: locale)
        return calendar.isDate(end, inSameDayAs: now) ? "Until \(time)" : "Until tomorrow \(time)"
    }

    static func timeText(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
    }
}

/// The accounts that can carry a nickname, keyed by their raw ids. Case order is the stable
/// display order: Codex 1, Codex 2, Claude, Claude 2.
public enum AccountRef: String, CaseIterable, Hashable, Sendable {
    case codex
    case codex2
    case claude
    case claude2
    case antigravity
    case devin

    public init(_ id: CodexAccountID) {
        switch id {
        case .codex: self = .codex
        case .codex2: self = .codex2
        }
    }

    public init(_ id: ClaudeAccountID) {
        switch id {
        case .claude: self = .claude
        case .claude2: self = .claude2
        }
    }

    public var provider: MenuBarProvider {
        switch self {
        case .codex, .codex2: .codex
        case .claude, .claude2: .claude
        case .antigravity: .antigravity
        case .devin: .devin
        }
    }

    /// Full name for account headings and enable switches.
    public var headingTitle: String {
        switch self {
        case .codex: "Codex account 1"
        case .codex2: "Codex account 2"
        case .claude: "Claude account 1"
        case .claude2: "Claude account 2"
        case .antigravity: "Antigravity"
        case .devin: "Devin"
        }
    }

    /// The account's name while it has no nickname: the provider, with "2" for a second account.
    public var defaultName: String {
        switch self {
        case .codex2, .claude2: "\(provider.displayName) 2"
        case .codex, .claude, .antigravity, .devin: provider.displayName
        }
    }

    /// Short name for compact controls, limit rows and tooltips.
    public var title: String {
        switch self {
        case .codex: "Codex 1"
        case .codex2: "Codex 2"
        case .claude: "Claude"
        case .claude2: "Claude 2"
        case .antigravity: "Antigravity"
        case .devin: "Devin"
        }
    }
}

/// Nickname rules. Nicknames come only from the user's typed text, never from probe data.
public enum AccountNickname {
    public static let maxLength = 24

    /// Trims, turns internal newlines and control characters into spaces, clips to 24
    /// characters and trims again. nil means no nickname (the same as Reset).
    public static func normalize(_ text: String) -> String? {
        // Control means category Cc only: `CharacterSet.controlCharacters` also holds format
        // characters such as the zero-width joiner inside emoji like 🧑‍💻.
        let flattened = String(text.map { character in
            character.unicodeScalars.contains { CharacterSet.newlines.contains($0) || $0.properties.generalCategory == .control }
                ? " " : character
        })
        let clipped = String(flattened.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxLength))
        let result = clipped.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    /// A stored value is kept only if it is already normalized.
    static func isValidStored(_ value: String) -> Bool {
        normalize(value) == value
    }

    public static func displayLabel(for account: AccountRef, nickname: String?) -> String {
        guard let normalized = nickname.flatMap(normalize) else { return account.defaultName }
        let clean = MenuBarText.sanitize(normalized)
        func comparison(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .filter { $0.isLetter || $0.isNumber }
        }
        let provider = account.provider.displayName
        return comparison(clean).hasPrefix(comparison(provider)) ? clean : "\(provider) · \(clean)"
    }

    public static func headerLabel(for account: AccountRef, nickname: String?) -> String {
        displayLabel(for: account, nickname: nickname)
    }

}

/// A menu described as data (1.0c), so the gear and right-now menus are unit-tested without UI
/// and 1.0d's right-click `NSMenu` can reuse the same trees.
public indirect enum MenuNode {
    case header(String)
    /// An action row. `value` is drawn right-aligned in secondary color; `checked` shows a check.
    /// `shortcut` is a Command key equivalent. A disabled row can explain itself in `toolTip`.
    case item(title: String, value: String? = nil, checked: Bool = false, shortcut: String = "",
              enabled: Bool = true, toolTip: String? = nil, action: @MainActor () -> Void)
    case submenu(title: String, value: String? = nil, children: [MenuNode])
    /// A disabled, informational row.
    case note(String)
    case separator

    public var title: String? {
        switch self {
        case .header(let title), .note(let title), .item(let title, _, _, _, _, _, _), .submenu(let title, _, _): title
        case .separator: nil
        }
    }

    public var value: String? {
        switch self {
        case .item(_, let value, _, _, _, _, _), .submenu(_, let value, _): value
        default: nil
        }
    }

    public var isChecked: Bool {
        if case .item(_, _, let checked, _, _, _, _) = self { return checked }
        return false
    }

    public var shortcut: String {
        if case .item(_, _, _, let shortcut, _, _, _) = self { return shortcut }
        return ""
    }

    public var isEnabled: Bool {
        switch self {
        case .item(_, _, _, _, let enabled, _, _): enabled
        case .submenu: true
        default: false
        }
    }

    public var children: [MenuNode] {
        if case .submenu(_, _, let children) = self { return children }
        return []
    }

    /// Runs an action row; other rows do nothing.
    @MainActor public func perform() {
        if case .item(_, _, _, _, _, _, let action) = self { action() }
    }
}

@MainActor
public enum PanelMenus {
    public static func gear(
        openSettings: @escaping @MainActor () -> Void,
        quit: @escaping @MainActor () -> Void
    ) -> [MenuNode] {
        [
            .item(title: "Settings…", action: openSettings),
            .separator,
            .item(title: "Quit Vigil", action: quit),
        ]
    }

    /// The status item's right-click menu: Keep awake ▸, Refresh usage ⌘R, Settings… ⌘,,
    /// Quit Vigil ⌘Q. The root carries no current values, so its real shortcuts reserve no
    /// column in the value-bearing submenus. Building it runs no action and starts no refresh.
    public static func statusItem(
        store: ThreadStore,
        settings: SettingsStore,
        canRefresh: Bool,
        refreshDisabledReason: String?,
        refresh: @escaping @MainActor () -> Void,
        openSettings: @escaping @MainActor () -> Void,
        custom: @escaping @MainActor () -> Void,
        quit: @escaping @MainActor () -> Void,
        now: @escaping @MainActor () -> Date = Date.init
    ) -> [MenuNode] {
        [
            .submenu(title: "Keep awake", value: nil,
                     children: rightNow(store: store, presets: settings.holdPresets, custom: custom, now: now)),
            .item(title: "Refresh usage", shortcut: "r", enabled: canRefresh,
                  toolTip: canRefresh ? nil : refreshDisabledReason, action: refresh),
            .item(title: "Settings…", shortcut: ",", action: openSettings),
            .item(title: "Quit Vigil", shortcut: "q", action: quit),
        ]
    }

    /// Shared by the panel and status menu; actions read the hold and clock at selection time.
    public static func rightNow(
        store: ThreadStore, presets: [RightNowHold],
        custom: @escaping @MainActor () -> Void,
        now: @escaping @MainActor () -> Date = Date.init
    ) -> [MenuNode] {
        // B40: hidden when the lid can't be read (a desktop Mac).
        let choices: [RightNowHold] = [.automatic, .untilDismissed] + (store.lidIsReadable ? [.untilLidOpens] : [])
            + presets
        var nodes = choices.map { choice in
            let blocked = choice == .untilLidOpens ? untilLidOpensBlocker(store.closedLid) : nil
            return MenuNode.item(title: choice.label,
                          checked: choice == .automatic && store.hold == .automatic
                            || choice == .untilDismissed && store.hold == .untilDismissed
                            || choice == .untilLidOpens && store.hold == .untilLidOpens,
                          enabled: blocked == nil, toolTip: blocked,
                          action: { store.hold = choice.hold(now: now()) })
        }
        nodes.append(.item(title: "Custom…", action: custom))
        if case .until = store.hold {
            nodes += [
                .item(title: "+15 min", action: { store.extendHold(by: 900, now: now()) }),
                .item(title: "Return to Automatic", action: { store.hold = .automatic }),
            ]
        }
        return nodes + [
            .separator,
            .note(store.manualHoldsHonorCutoff ? "Your keep-awake pauses on low battery" : "Your keep-awake keeps going on low battery"),
        ]
    }

    /// Why "Until lid opens" is greyed out; nil when closed-lid protection is ready.
    static func untilLidOpensBlocker(_ closedLid: ClosedLidController) -> String? {
        if !closedLid.enabled { return "Turn on Keep awake with the lid closed in Settings" }
        return closedLid.state.needsAttention ? "Closed-lid protection needs setup" : nil
    }
}
