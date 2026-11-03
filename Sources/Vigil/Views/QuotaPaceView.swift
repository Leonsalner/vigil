import SwiftUI

/// One selection for the entire panel; dismissing an old popover cannot close its replacement.
enum QuotaDetailSelection: Hashable {
    case quota(QuotaKey)
    case ticket(String)
    /// The list of other apps keeping the Mac awake, under the awake menu.
    case awakeBlockers

    static func presented(_ detail: Self, selection: Binding<Self?>) -> Binding<Bool> {
        Binding(get: { selection.wrappedValue == detail }, set: { shown in
            if shown { selection.wrappedValue = detail }
            else if selection.wrappedValue == detail { selection.wrappedValue = nil }
        })
    }

    /// Any quota of this account presents its popup; rows choose the key, so true never invents one.
    static func quotaPresented(provider: String, slot: String, selection: Binding<Self?>) -> Binding<Bool> {
        Binding(get: { selection.wrappedValue?.quotaKey(provider: provider, slot: slot) != nil }, set: { shown in
            if !shown, selection.wrappedValue?.quotaKey(provider: provider, slot: slot) != nil { selection.wrappedValue = nil }
        })
    }

    /// One Codex account host shows either its reset ticket or any of its quotas.
    static func accountPresented(provider: String, slot: String, selection: Binding<Self?>) -> Binding<Bool> {
        Binding(get: { selection.wrappedValue?.belongs(provider: provider, slot: slot) == true }, set: { shown in
            if !shown, selection.wrappedValue?.belongs(provider: provider, slot: slot) == true { selection.wrappedValue = nil }
        })
    }

    /// The open target closes; anything else becomes the target. One write, never nil in between,
    /// so the account's popup swaps its content in place (B51 U2).
    static func toggled(_ current: Self?, _ detail: Self) -> Self? {
        current == detail ? nil : detail
    }

    /// A panel click on a row or ticket.
    static func open(_ detail: Self, selection: Binding<Self?>) {
        popoverLog.debug("detail open \(String(describing: detail), privacy: .public) current \(String(describing: selection.wrappedValue), privacy: .public)")
        selection.wrappedValue = toggled(selection.wrappedValue, detail)
    }

    func belongs(provider: String, slot: String) -> Bool {
        if case .ticket(let ticket) = self { return provider == "codex" && ticket == slot }
        return quotaKey(provider: provider, slot: slot) != nil
    }

    func quotaKey(provider: String, slot: String) -> QuotaKey? {
        if case .quota(let key) = self, key.provider == provider, key.slot == slot { return key }
        return nil
    }

    /// Clears this account's quota selection once its key is no longer available; never substitutes.
    static func retained(_ selection: Self?, provider: String, slot: String, available: [QuotaKey]) -> Self? {
        guard let key = selection?.quotaKey(provider: provider, slot: slot), !available.contains(key) else { return selection }
        return nil
    }
}

extension View {
    /// Escape closes the open popup. A hidden cancel button, like the panel's ⌘Q: nothing in a
    /// popup takes keyboard focus, so `onExitCommand` never fires.
    @ViewBuilder
    func escapeCloses(_ selection: Binding<QuotaDetailSelection?>, when active: Bool = true) -> some View {
        background {
            if active {
                Button("Close") { selection.wrappedValue = nil }.keyboardShortcut(.cancelAction).hidden()
            }
        }
    }
}

/// One visible full-bar window with the same key and pace its row shows.
struct QuotaPaceDetailItem: Identifiable {
    let key: QuotaKey
    let item: UsageWindowItem
    let pace: QuotaPace
    /// The model's display name for a model limit; nil for account limits.
    var scope: String?
    /// LF1 results; the learned line follows it live.
    var forecaster: QuotaForecaster?

    var id: QuotaKey { key }
    var lastKnown: Bool { item.retainedAge != nil || item.accountStale }

    init(provider: String, slot: String, item: UsageWindowItem, now: Date, evidence: QuotaPace.Evidence, scope: String? = nil,
         forecaster: QuotaForecaster? = nil) {
        key = QuotaKey(provider: provider, slot: slot, durationMinutes: item.window.durationMinutes, modelID: item.modelID)
        self.item = item
        pace = QuotaPace(window: item.window, fresh: item.retainedAge == nil && !item.accountStale, now: now, evidence: evidence)
        self.scope = scope
        self.forecaster = forecaster
    }

    /// Only for a fresh reading whose reset is still ahead, and only the result made for exactly this reading.
    @MainActor var learned: LearnedForecast? {
        lastKnown || pace.average == .resetDue ? nil : forecaster?.forecast(for: key, window: item.window)
    }
}

/// Re-renders its content when the forecaster publishes new results.
private struct LearnedObserving<Content: View>: View {
    @ObservedObject var forecaster: QuotaForecaster
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

/// One segment per limit, in source order: "5 hours", "Weekly", then each model's weekly limit.
struct QuotaAccountNavigation {
    struct Tab: Identifiable {
        let key: QuotaKey
        let title: String
        /// Hover help (and VoiceOver help) for a model segment, e.g. "Fable weekly limit".
        let help: String?
        var id: QuotaKey { key }
    }

    let tabs: [Tab]

    init(_ entries: [QuotaPaceDetailItem]) {
        tabs = entries.map { entry in
            guard let model = entry.key.modelID else {
                return Tab(key: entry.key, title: entry.key.durationMinutes == 300 ? "5 hours" : "Weekly", help: nil)
            }
            let name = entry.scope ?? model
            // Duplicate display names keep the model id, as the old scope menu did.
            let title = entries.filter { $0.key.modelID != nil && ($0.scope ?? $0.key.modelID) == name }.count > 1 ? "\(name) (\(model))" : name
            return Tab(key: entry.key, title: title, help: "\(title) weekly limit")
        }
    }
}

/// The account popup: header, one segment per limit (5 hours, Weekly, models), then the panes.
struct QuotaAccountDetails: View {
    let name: String
    let provider: MenuBarProvider
    let entries: [QuotaPaceDetailItem]
    @Binding var selection: QuotaDetailSelection?
    let now: Date
    var maxHeight: CGFloat = 420
    @State private var fixedHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 280
    private static let inset: CGFloat = 12

    private var navigation: QuotaAccountNavigation { QuotaAccountNavigation(entries) }
    private var selected: QuotaKey? {
        guard case .quota(let key) = selection, entries.contains(where: { $0.key == key }) else { return nil }
        return key
    }

    var body: some View {
        let viewportHeight = min(contentHeight, max(80, maxHeight - fixedHeight - 10 - 2 * Self.inset))
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                header
                if let selected { controls(selected) }
            }
            .background(heightReader { fixedHeight = $0 })
            ScrollView {
                // SwiftUI snaps to the new pane height; the popup controller eases the popover to it.
                panes.background(heightReader { contentHeight = $0 })
            }
            .scrollClipDisabled(contentHeight <= viewportHeight)
            .frame(height: viewportHeight)
        }
        .padding(Self.inset)
        .frame(width: Self.width)
        // Top-pinned for any proposed height, like the panel root: the popup controller sizes the
        // popover to this view's ideal size, so the header holds still while the edge moves.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .escapeCloses($selection)
    }

    private var header: some View { PopupHeader(name: name, provider: provider, trailing: "Quota forecasts") }

    @ViewBuilder
    private func controls(_ key: QuotaKey) -> some View {
        let tabs = navigation.tabs
        if tabs.count > 1 {
            let picker = Picker("Limit", selection: Binding(get: { key }, set: { select($0) })) {
                ForEach(tabs) { tab in
                    // The native segment's tooltip doubles as its VoiceOver help.
                    Text(tab.title).tag(tab.key).help(tab.help ?? "")
                }
            }
            .labelsHidden()
            .controlSize(.small)
            // Segments while they fit the popup width; a pop-up menu for many long model names.
            ViewThatFits(in: .horizontal) {
                picker.pickerStyle(.segmented)
                picker.pickerStyle(.menu)
            }
        } else if let tab = tabs.first {
            Text(tab.title).font(.callout.weight(.semibold)).help(tab.help ?? "")
        }
    }

    /// Panes share one stack sized to the selected pane. The old one fades out as the new one fades
    /// in, on the popup resize's 0.25 s curve; on a shrink its lower lines run past the viewport
    /// until the edge wipes them.
    private var panes: some View {
        ZStack(alignment: .topLeading) {
            ForEach(entries) { entry in
                let active = entry.key == selected
                pane(entry)
                    .animation(PanelMotion.paneFade(reduceMotion: reduceMotion)) { $0.opacity(active ? 1 : 0) }
                    .frame(height: active ? nil : 0, alignment: .top)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
            }
        }
    }

    @ViewBuilder
    private func pane(_ entry: QuotaPaceDetailItem) -> some View {
        if let forecaster = entry.forecaster {
            LearnedObserving(forecaster: forecaster) {
                QuotaPaceDetails(window: entry.item.window, pace: entry.pace, now: now, lastKnown: entry.lastKnown, learned: entry.learned)
            }
        } else {
            QuotaPaceDetails(window: entry.item.window, pace: entry.pace, now: now, lastKnown: entry.lastKnown)
        }
    }

    private func select(_ key: QuotaKey) {
        if selection != .quota(key) { selection = .quota(key) }
    }

    private func heightReader(_ update: @escaping (CGFloat) -> Void) -> some View {
        GeometryReader { geometry in
            Color.clear
                .onAppear { update(geometry.size.height) }
                .onChange(of: geometry.size.height) { _, height in update(height) }
        }
    }
}

/// A limit or reset popup's header: provider mark and account name, a secondary note at right.
struct PopupHeader: View {
    let name: String
    let provider: MenuBarProvider
    let trailing: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(nsImage: ProviderArtwork.mark(provider))
                .resizable().renderingMode(.template)
                .foregroundStyle(UsageAccountHeader.markColor(provider, colorScheme))
                .frame(width: 14, height: 14)
                .alignmentGuide(.firstTextBaseline) { $0.height / 2 + NSFont.preferredFont(forTextStyle: .body).capHeight / 2 }
                .accessibilityHidden(true)
            Text(name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.tail).help(name)
            Spacer(minLength: 6)
            Text(trailing).font(.callout).foregroundStyle(.secondary).fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name), \(trailing.lowercased())")
        .accessibilityAddTraits(.isHeader)
    }
}

/// One limit's pace and both projections.
struct QuotaPaceDetails: View {
    let window: UsageWindow
    let pace: QuotaPace
    var now: Date = .now
    var lastKnown = false
    /// LF1's one learned line, below both projections.
    var learned: LearnedForecast?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text((lastKnown ? "Last known · " : "") + pace.position.rawValue).font(.body.weight(.semibold))
                if let elapsed = pace.elapsedPercent {
                    Text("\(UsageFormat.percent(window.usedPercent)) used · \(UsageFormat.percent(elapsed)) even pace")
                        .foregroundStyle(.secondary)
                }
                Text("Updated \(UsageFormat.age(max(0, now.timeIntervalSince(window.observedAt)))) ago")
                    .foregroundStyle(.secondary)
                    .help("Observed \(UsageFormat.detail(window.observedAt))")
            }
            Divider()
            Text("If this rate continues").font(.caption).foregroundStyle(.secondary)
            projection("Window average", "Window so far", pace.average)
            projection("Recent measured", recentSpan, pace.recent)
            if let learned {
                Divider()
                Text(learned.text).fontWeight(.semibold)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(learned.help)
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("Observed \(UsageFormat.detail(window.observedAt)) · " + UsageFormat.resetHelp(window))
    }

    var recentLabel: String { "Recent measured · \(recentSpan)" }

    private var recentSpan: String {
        let span = pace.recentSpan ?? QuotaPace.horizon(minutes: window.durationMinutes)
        let duration = span == 0 ? "0m" : (span < 60 ? "<1m" : QuotaPace.interval(span))
        let delta = pace.recentIncrease.map { increase in
            let points = Int(increase.rounded())
            return " (\(points >= 0 ? "+" : "")\(points) point\(abs(points) == 1 ? "" : "s"))"
        } ?? ""
        return "last \(duration)\(delta)"
    }

    private func projection(_ title: String, _ detail: String, _ result: QuotaPace.Projection) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title) · \(detail)").foregroundStyle(.secondary)
            Text(result.text).fontWeight(.semibold)
            if case .invalidated(let reason) = result {
                Text(reason.text).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}
