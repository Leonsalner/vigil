import SwiftUI

/// Shared formatting for usage windows (plan §B). Values are percent **used**.
enum UsageFormat {
    /// Formatted from the Double itself: `Int(value)` traps above Int.max.
    static func percent(_ value: Double) -> String { String(format: "%.0f", value.rounded() + 0) + "%" }

    /// Exact stated value for VoiceOver; never clamped.
    static func spokenPercent(_ value: Double) -> String {
        let number = String(format: value.rounded() == value ? "%.0f" : "%.1f", value)
        return "\(number) percent used"
    }

    /// A window with no reset time and nothing used has not started yet.
    static func notStarted(_ date: Date?, used: Double) -> Bool { date == nil && used <= 0 }

    static func reset(_ date: Date?, used: Double, now: Date, calendar: Calendar = .current) -> String {
        if notStarted(date, used: used) { return "Not started" }
        guard let date else { return "Reset time unknown" }
        let remaining = date.timeIntervalSince(now)
        if remaining <= 0 { return "Reset due · awaiting refresh" }
        if remaining < 86_400 {
            let minutes = Int(remaining / 60)
            return minutes < 60 ? "Resets in \(max(1, minutes))m" : "Resets in \(minutes / 60)h \(minutes % 60)m"
        }
        // A weekday alone is ambiguous when it is today's or six or more days away: add the date.
        let sameWeekday = calendar.component(.weekday, from: date) == calendar.component(.weekday, from: now)
        if sameWeekday || remaining >= 6 * 86_400 {
            return "Resets " + date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
        }
        return "Resets " + date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    static func spokenReset(_ date: Date?, used: Double, now: Date) -> String {
        if notStarted(date, used: used) { return "not started" }
        guard let date else { return "reset time unknown" }
        let remaining = date.timeIntervalSince(now)
        if remaining <= 0 { return "reset due, awaiting refresh" }
        if remaining < 86_400 {
            let formatter = DateComponentsFormatter()
            formatter.allowedUnits = remaining < 3_600 ? [.minute] : [.hour, .minute]
            formatter.unitsStyle = .full
            return "resets in " + (formatter.string(from: max(60, remaining)) ?? "")
        }
        return "resets " + detail(date)
    }

    static func reset(_ window: UsageWindow, now: Date) -> String {
        window.isNotStarted ? "Not started" : reset(window.resetsAt, used: window.usedPercent, now: now)
    }

    static func spokenReset(_ window: UsageWindow, now: Date) -> String {
        window.isNotStarted ? "not started" : spokenReset(window.resetsAt, used: window.usedPercent, now: now)
    }

    static func resetHelp(_ window: UsageWindow) -> String {
        window.isNotStarted ? "Starts with your next use" : resetHelp(window.resetsAt, used: window.usedPercent)
    }

    /// Tooltip reset line.
    static func resetHelp(_ date: Date?, used: Double) -> String {
        if notStarted(date, used: used) { return "Starts with your next use" }
        return date.map { "Resets \(detail($0))" } ?? "Reset time unknown"
    }

    /// Full date, time and time zone for tooltips and accessibility.
    static func detail(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute().timeZone(.specificName(.short)))
    }

    /// When cached limits were read: "14:02", "Yesterday 22:14", or a short date beyond
    /// yesterday ("26 Oct 22:14"), in the user's locale and 24/12-hour setting.
    static func cachedStamp(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday \(time)"
        }
        return "\(date.formatted(.dateTime.day().month(.abbreviated))) \(time)"
    }

    /// The status line while an account shows cached limits from the last launch.
    static func cachedStatus(_ receivedAt: Date, now: Date, refreshing: Bool) -> String {
        "Cached · \(cachedStamp(receivedAt, now: now))" + (refreshing ? " · refreshing…" : "")
    }

    static func age(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "\(Int(seconds))s" }
        if seconds < 3_600 { return "\(Int(seconds / 60))m" }
        if seconds < 86_400 { return "\(Int(seconds / 3_600))h" }
        return "\(Int(seconds / 86_400))d"
    }

    static func spokenAge(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 1
        formatter.unitsStyle = .full
        return formatter.string(from: max(60, seconds)) ?? ""
    }
}

/// One usage window to draw. `retainedAge` is set only for a window carried over from an earlier
/// reading, and is that window's own observation age (D4).
struct UsageWindowItem: Identifiable {
    let id: String
    let label: String
    let window: UsageWindow
    let retainedAge: TimeInterval?
    /// The whole account reading is stale (failure, previous account, past the cutoff).
    var accountStale = false
    var modelID: String? = nil
}

/// The fixed bar palette (1.0): blue below 75%, orange from 75%, red from 90%. Never the accent.
enum UsageLevel: Equatable {
    case normal
    case high
    case critical

    init(percent: Double) {
        if percent >= 90 {
            self = .critical
        } else if percent >= 75 {
            self = .high
        } else {
            self = .normal
        }
    }

    var color: Color {
        switch self {
        case .normal: .blue
        case .high: .orange
        case .critical: .red
        }
    }
}

struct UsageBar: View {
    /// Percent used, as displayed (it may be mid-transition).
    let percent: Double
    var height: CGFloat = 8
    var elapsedPercent: Double? = nil
    @Environment(\.colorSchemeContrast) private var contrast

    init(percent: Double, height: CGFloat = 8, elapsedPercent: Double? = nil) {
        self.percent = percent
        self.height = height
        self.elapsedPercent = elapsedPercent
    }

    init(window: UsageWindow, height: CGFloat = 8) {
        self.init(percent: window.usedPercent, height: height)
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            Capsule().fill(contrast == .increased ? Color.secondary.opacity(0.45) : Color(nsColor: .quaternaryLabelColor))
                .overlay(alignment: .leading) {
                    Capsule().fill(Self.color(for: percent)).frame(width: width * min(1, max(0, percent / 100)))
                }
                // Overlays never size the track; the edged marker stays inside it.
                .overlay(alignment: .leading) {
                    if let elapsedPercent {
                        Color.primary.opacity(0.8)
                            .frame(width: 1)
                            .padding(.horizontal, 0.5)
                            .background(Color(nsColor: .windowBackgroundColor).opacity(0.85))
                            .frame(height: height - 2)
                            .offset(x: max(0, min(width - 2, width * elapsedPercent / 100 - 1)))
                    }
                }
                .clipShape(Capsule())
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }

    static func color(for percent: Double) -> Color { UsageLevel(percent: percent).color }
}

/// Usage row "B": `Window · reset` at left, `N% used` at right, a full-width 8 pt bar below.
struct UsageWindowRow: View {
    let account: String
    let item: UsageWindowItem
    let now: Date
    var provider = "codex"
    var slot = "codex"
    var evidence = QuotaPace.Evidence()
    /// A failed or paused account keeps its last values, dimmed (D4); the hover fill is not.
    var dimmed = false
    @Binding var detailSelection: QuotaDetailSelection?

    init(account: String, item: UsageWindowItem, now: Date, provider: String = "codex", slot: String = "codex",
         detailSelection: Binding<QuotaDetailSelection?> = .constant(nil), evidence: QuotaPace.Evidence = .init(),
         dimmed: Bool = false) {
        self.account = account
        self.item = item
        self.now = now
        self.provider = provider
        self.slot = slot
        self.evidence = evidence
        self.dimmed = dimmed
        _detailSelection = detailSelection
    }

    private var key: QuotaKey {
        QuotaKey(provider: provider, slot: slot, durationMinutes: item.window.durationMinutes, modelID: item.modelID)
    }

    private var pace: QuotaPace {
        QuotaPace(window: item.window, fresh: item.retainedAge == nil && !item.accountStale, now: now, evidence: evidence)
    }

    var body: some View {
        Button { QuotaDetailSelection.open(.quota(key), selection: $detailSelection) } label: {
            rowContent.foregroundStyle(.primary).opacity(dimmed ? 0.55 : 1)
        }
        // The open forecast keeps its row pressed.
        .buttonStyle(PanelHoverStyle.row(held: detailSelection == .quota(key)))
        .help("\(item.label). \(pace.position.rawValue). Click for pace and both projections. " + UsageFormat.resetHelp(item.window))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(account), \(item.label)")
        .accessibilityValue(spokenValue + ", " + pace.position.rawValue)
        .accessibilityHint("Shows pace and both projections")
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    labelLine
                    Spacer(minLength: 4)
                    percentLabel
                }
                // Larger text sizes: the percent moves under the label rather than clipping.
                VStack(alignment: .leading, spacing: 2) {
                    labelLine
                    percentLabel
                }
            }
            AcceptedValueReader(value: acceptedValue) { percent in
                UsageBar(percent: percent, elapsedPercent: pace.elapsedPercent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var labelLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(item.label).truncationMode(.tail)
            Text("·").foregroundStyle(.tertiary)
            // The reset text gives way first, so the stale tag is never cut.
            Text(UsageFormat.reset(item.window, now: now))
                .font(.callout)
                .foregroundStyle(.secondary)
                .truncationMode(.tail)
                .layoutPriority(-1)
            if let age = item.retainedAge {
                Label("stale · \(UsageFormat.age(age))", systemImage: "clock.badge.exclamationmark")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .layoutPriority(1)
            }
        }
        .lineLimit(1)
        .frame(minWidth: 0, idealWidth: 80, maxWidth: .infinity, alignment: .leading)
    }

    /// Percent and bar move together, only for a fresh reading of this account's window.
    private var acceptedValue: AcceptedValue {
        AcceptedValue(identity: "\(account)/\(item.id)", value: item.window.usedPercent,
                      isFresh: item.retainedAge == nil && !item.accountStale)
    }

    private var percentLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            AcceptedValueReader(value: acceptedValue) { percent in
                Text(UsageFormat.percent(percent))
                    .contentTransition(.numericText(value: percent))
            }
            .font(.title3.weight(.semibold).monospacedDigit())
            Text("used")
                .font(.callout)
                .foregroundStyle(.secondary)
            Group {
                if let symbol = pace.position.symbol { Image(systemName: symbol) }
                else { Text("–") }
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: 14)
            .accessibilityHidden(true)
        }
        .fixedSize()
    }

    private var spokenValue: String {
        let freshness = item.retainedAge.map { "stale \(UsageFormat.spokenAge($0))" } ?? (item.accountStale ? "stale" : "current")
        return "\(UsageFormat.spokenPercent(item.window.usedPercent)), \(UsageFormat.spokenReset(item.window, now: now)), \(freshness)"
    }
}

/// Display-only summary; a capped detail list never changes the authoritative count.
struct BankedResetPresentation: Equatable {
    let text: String
    let help: String
    let isUrgent: Bool
    let isHidden: Bool
    let isDimmed: Bool

    init(summary: BankedResets?, stale: Bool, age: TimeInterval?, now: Date, atRiskLimits: [String] = []) {
        isHidden = summary?.count == 0
        isDimmed = stale || summary == nil
        let count = summary.map { String($0.count) } ?? "?"
        let lastKnown = stale ? "last known " : ""
        let noun = summary?.count == 1 ? "banked reset" : "banked resets"
        let atRisk = !stale && (summary?.count ?? 0) > 0 && !atRiskLimits.isEmpty
        let riskHelp = atRisk ? "; reset available · " + atRiskLimits.joined(separator: ", ") : ""
        let ageText = age.map { "; updated \(UsageFormat.age($0)) ago" } ?? "; no successful refresh"
        guard let summary else {
            text = count
            help = "Banked resets unknown" + ageText
            isUrgent = false
            return
        }
        guard let expiry = summary.soonestExpiry else {
            text = atRisk ? "\(count) · reset available" : count
            help = "\(lastKnown)\(count) \(noun); expiry unknown" + ageText + riskHelp
            isUrgent = atRisk
            return
        }
        let remaining = expiry.timeIntervalSince(now)
        let expiring = remaining <= 86_400
        isUrgent = expiring || atRisk
        let relative = remaining <= 0 ? "expiry due · awaiting refresh" : "expires in \(UsageFormat.age(max(60, remaining)))"
        text = expiring ? "\(count) · \(remaining <= 0 ? "awaiting refresh" : UsageFormat.age(max(60, remaining)))" : (atRisk ? "\(count) · reset available" : count)
        help = "\(lastKnown)\(count) \(noun); soonest reported expiry \(UsageFormat.detail(expiry)) (\(relative))" + ageText + riskHelp
    }
}

/// Account name and an always-laid-out refresh indicator slot, so a probe start or end never
/// changes the row height. The name is the raw id or the user's nickname; emails are never shown.
struct UsageAccountHeader: View {
    let name: String
    let isRefreshing: Bool
    var provider: MenuBarProvider = .codex
    var bankedResets: BankedResets?
    var showsBankedResets = false
    var bankedStale = false
    var bankedAge: TimeInterval?
    var now: Date = .now
    var ticketSlot = "codex"
    var atRiskLimits: [String] = []
    var detailSelection: Binding<QuotaDetailSelection?> = .constant(nil)
    var badge: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.panelValueMotion) private var valueMotion

    var body: some View { content(reduceMotion: reduceMotion, colorScheme: colorScheme) }

    func openTicket() { QuotaDetailSelection.open(.ticket(ticketSlot), selection: detailSelection) }

    static func markColor(_ provider: MenuBarProvider, _ colorScheme: ColorScheme) -> Color {
        switch provider {
        case .claude: Color(red: 217 / 255, green: 119 / 255, blue: 87 / 255)
        case .antigravity, .devin: .primary
        case .codex: colorScheme == .dark ? .white : .black
        }
    }

    @ViewBuilder
    func content(reduceMotion: Bool, colorScheme: ColorScheme) -> some View {
        let banked = BankedResetPresentation(summary: bankedResets, stale: bankedStale, age: bankedAge, now: now, atRiskLimits: atRiskLimits)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(nsImage: ProviderArtwork.panelMark(provider))
                .resizable()
                .renderingMode(provider == .antigravity ? .original : .template)
                .foregroundStyle(Self.markColor(provider, colorScheme))
                .frame(width: 14, height: 14)
                .alignmentGuide(.firstTextBaseline) { $0.height / 2 + NSFont.preferredFont(forTextStyle: .body).capHeight / 2 }
                .accessibilityHidden(true)
            Text(name)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            if showsBankedResets, !banked.isHidden {
                // The account block presents the details; one click anywhere in the padded target opens them.
                Button(action: openTicket) {
                    HStack(spacing: 4) {
                        Image(nsImage: ProviderArtwork.ticket).resizable().renderingMode(.template)
                            .frame(width: 15, height: 11)
                        // Rolls like the headline count; a stale or unknown count changes in place.
                        Text(banked.text).monospacedDigit().lineLimit(1)
                            .contentTransition(.numericText(value: Double(bankedResets?.count ?? 0)))
                            .animation(valueMotion && !banked.isDimmed ? PanelMotion.spring : nil, value: bankedResets?.count)
                    }
                    .padding(.horizontal, 2)
                    .frame(minHeight: 24)
                    // Dims the ticket, not its hover fill.
                    .opacity(banked.isDimmed ? 0.5 : 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PanelHoverStyle.control(held: detailSelection.wrappedValue == .ticket(ticketSlot)))
                .font(.callout)
                .foregroundStyle(banked.isUrgent ? Color.orange : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                .help(banked.help)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(banked.help)
                .accessibilityHint("Shows available resets and reported expiries")
            }
            if let badge {
                Label(badge, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 4)
            Group {
                if reduceMotion {
                    Text("Refreshing…").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .fixedSize()
            .opacity(isRefreshing ? 1 : 0)
            .accessibilityHidden(!isRefreshing)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue([badge, showsBankedResets && !banked.isHidden ? banked.help : nil, isRefreshing ? "refreshing" : nil].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Account-level status under the windows: red for a real failure, gray for stale, paused or
/// informational notes. Every state carries a symbol and words, never color alone.
struct UsageStatusLine<Action: View>: View {
    let text: String
    let symbol: String
    let isError: Bool
    @ViewBuilder let action: Action

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            action
        }
        .font(.callout)
        .foregroundStyle(isError ? Color.red : Color.secondary)
    }
}

extension UsageStatusLine where Action == EmptyView {
    init(text: String, isError: Bool) {
        self.init(
            text: text,
            symbol: isError ? "exclamationmark.triangle.fill" : "clock",
            isError: isError,
            action: { EmptyView() }
        )
    }
}

/// Re-evaluates its content every second, so a control gated by the 15 s per-account cooldown
/// enables at the boundary instead of waiting for a store change or the 30 s value tick.
struct CooldownAware<Content: View>: View {
    @Environment(RelativeTimeClock.self) private var clock: RelativeTimeClock?
    @ViewBuilder let content: () -> Content

    var body: some View {
        if let clock {
            // Share the panel's update pass instead of scheduling a second layout each second.
            let _ = clock.now
            content()
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { _ in content() }
        }
    }
}

/// A text-style accent action with a 28 pt target, for Retry, Check Again and Refresh.
struct PanelActionButton: View {
    let title: String
    var systemImage: String?
    var enableAnimation: Animation? = nil
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Group {
                if let systemImage {
                    Label(title, systemImage: systemImage)
                } else {
                    Text(title)
                }
            }
            .font(.callout)
            .padding(.horizontal, 4)
            .frame(minHeight: 24)
            .contentShape(Rectangle())
            // Accent only on interactive elements; a surrounding status style must not recolor it.
            // Disabled reads as an unavailable control, not a caption.
            .foregroundStyle(isEnabled ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))
            .animation(isEnabled ? enableAnimation : nil, value: isEnabled)
        }
        .buttonStyle(PanelHoverStyle.control())
        .fixedSize()
    }
}
