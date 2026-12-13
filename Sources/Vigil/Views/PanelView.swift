import SwiftUI
import AppKit

/// Keep the headline age, awake menu and power status live without rebuilding Usage.
private struct TimedStatus<Content: View>: View {
    let clock: RelativeTimeClock
    @ViewBuilder let content: (Date) -> Content

    var body: some View { content(clock.now) }
}

/// The popover panel (1.0b): "Vigil" + gear, the thread-status headline with its collapsed
/// thread list and the awake line, then one divider above the stacked usage accounts. No footer.
public struct PanelView: View {
    @ObservedObject public var store: ThreadStore
    @ObservedObject public var usageStore: CodexUsageStore
    @ObservedObject public var claudeUsageStore: ClaudeUsageStore
    @ObservedObject public var settings: SettingsStore
    private let openSettings: @MainActor () -> Void
    private let openAccountsSettings: @MainActor () -> Void
    private let onSizeChange: @MainActor (CGSize, Bool) -> Void
    @ObservedObject var presentation: PanelPresentation

    @State private var detailSelection: QuotaDetailSelection?
    @State private var showsThreads: Bool
    @State private var fixedHeight: CGFloat = 0
    @State private var scrollContentHeight: CGFloat = 0
    /// Top-level rows whose agents are listed; collapsed by default and on every close.
    @State private var expandedGroups: Set<String> = []
    @StateObject private var gearAnchor = MenuAnchor()
    @StateObject private var awakeAnchor = MenuAnchor()
    @AccessibilityFocusState private var headlineFocused: Bool
    @FocusState private var headlineKeyboardFocused: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public static let width: CGFloat = 380
    /// The shared icon column: a 24 pt slot, a 10 pt gap and the 16 pt panel inset.
    static let iconColumn: CGFloat = 24
    static let iconGap: CGFloat = 10
    static let inset: CGFloat = 16
    private static let visibleThreadRows = 6
    static let threadRowHeight: CGFloat = 40
    /// The headline row's hover outset: 2pt vertically, so it never meets the Awake row (B47).
    static let headlineOutset = CGSize(width: PanelHoverStyle.rowOutset.width, height: 2)
    /// The gap between the headline and the Awake row.
    static let awakeGap: CGFloat = 4
    /// Always bars in the app; previews pass other values.
    let modelLimits: ClaudeModelLimitsSetting

    public init(
        store: ThreadStore,
        usageStore: CodexUsageStore,
        claudeUsageStore: ClaudeUsageStore,
        settings: SettingsStore,
        presentation: PanelPresentation? = nil,
        maxHeight: CGFloat = 720,
        startsExpanded: Bool = false,
        expandedGroups: Set<String> = [],
        modelLimits: ClaudeModelLimitsSetting = .automatic,
        onSizeChange: @escaping @MainActor (CGSize, Bool) -> Void = { _, _ in },
        openSettings: @escaping @MainActor () -> Void = {},
        openAccountsSettings: (@MainActor () -> Void)? = nil
    ) {
        self.modelLimits = modelLimits
        self.onSizeChange = onSizeChange
        self.store = store
        self.usageStore = usageStore
        self.claudeUsageStore = claudeUsageStore
        self.settings = settings
        self.openSettings = openSettings
        self.openAccountsSettings = openAccountsSettings ?? openSettings
        // The app passes its long-lived presentation; previews get a fixed cap.
        self.presentation = presentation ?? PanelPresentation(maxHeight: maxHeight)
        _showsThreads = State(initialValue: startsExpanded)
        _expandedGroups = State(initialValue: expandedGroups)
    }

    public var body: some View {
        let groups = attentionGroups
        let counts = AttentionCounts(groups: groups)
        let kind = headline(counts, now: Date()).kind
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                headerView
                headlineBlock(counts, kind: kind, canExpand: !groups.isEmpty)
                if !groups.isEmpty {
                    threadReveal(groups)
                }
                Divider().padding(.top, 2)
            }
            .background(heightReader { fixedHeight = $0 })

            ScrollView {
                UsageSection(
                    codex: usageStore, claude: claudeUsageStore, claude2: settings.claude2Store, antigravity: settings.antigravityStore,
                    devin: settings.devinStore,
                    modelLimits: modelLimits,
                    nicknames: settings.nicknames,
                    claude2Folder: settings.claude2Folder,
                    gettingStarted: kind == .gettingStarted,
                    allAccountsOff: settings.allAccountsOff,
                    openSettings: openAccountsSettings,
                    showsHighestUsed: settings.menuBarLimits.keys.contains(MenuBarLimit(.claude, .highest)),
                    showsClaude2HighestUsed: settings.menuBarLimits.keys.contains(MenuBarLimit(.claude2, .highest)),
                    detailSelection: $detailSelection,
                    detailMaxHeight: min(420, presentation.maxHeight),
                    providerStatus: settings.providerStatus
                )
                .padding([.horizontal, .bottom], Self.inset)
                .padding(.top, 10)
                .background(heightReader { scrollContentHeight = $0 })
            }
            // The usage region takes its content height up to the space left under the
            // per-open screen cap, then scrolls.
            .frame(height: min(scrollContentHeight, max(120, presentation.maxHeight - fixedHeight)))
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            onSizeChange(size, presentation.isShown && !reduceMotion)
        }
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        // ⌘Q while the panel is open; the gear menu's Quit row carries no shortcut column.
        .background(
            Button("Quit Vigil") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
                .hidden()
        )
        // ⌘, while the panel is open opens Settings, as the right-click menu's row does.
        .background(
            Button("Settings") { openSettings() }
                .keyboardShortcut(",")
                .hidden()
        )
        // ⌘R while the panel is open refreshes eligible accounts, as the right-click menu does.
        .background(
            Button("Refresh Usage") {
                UsageRefresh.refreshIfAllowed(codex: usageStore, claude: [claudeUsageStore, settings.claude2Store], antigravity: settings.antigravityStore,
                                              devin: settings.devinStore)
            }
            .keyboardShortcut("r")
            .hidden()
        )
        // Escape closes an open limit or reset popup; with none open it does what it did before.
        .escapeCloses($detailSelection, when: detailSelection != nil)
        .background(reduceTransparency ? Color(nsColor: .windowBackgroundColor) : Color.clear)
        .environment(\.panelValueMotion, presentation.isShown && !reduceMotion)
        .environment(store.relativeTime)
        .onChange(of: presentation.headlineFocusRequest) {
            guard presentation.isShown, presentation.openedByShortcut else { return }
            headlineFocused = true
            headlineKeyboardFocused = !groups.isEmpty
        }
        .onChange(of: presentation.openedByShortcut) { _, shortcut in
            if !shortcut {
                headlineKeyboardFocused = false
                headlineFocused = false
            }
        }
        .onChange(of: presentation.isShown) { _, shown in
            if !shown {
                headlineKeyboardFocused = false
                headlineFocused = false
                detailSelection = nil
            }
        }
        // A needs-you notification click: show the list and expand that row if it has agents.
        // `initial`: the click sets this before the panel view exists.
        .onChange(of: presentation.focusGroupID, initial: true) { _, id in
            guard let id else { return }
            showsThreads = true
            if groups.first(where: { $0.id == id })?.children.isEmpty == false { expandedGroups.insert(id) }
            presentation.focusGroupID = nil
        }
        // With nothing left to list, the disclosure closes so it never reopens stale.
        .onChange(of: groups.isEmpty) { _, empty in
            if empty { showsThreads = false }
        }
    }

    private func heightReader(_ update: @escaping (CGFloat) -> Void) -> some View {
        GeometryReader { geometry in
            Color.clear
                .onAppear { update(geometry.size.height) }
                .onChange(of: geometry.size.height) { _, height in update(height) }
        }
    }

    // MARK: - Header

    private var headerView: some View {
        HStack(spacing: 6) {
            Text("Vigil")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if store.lowBatteryActive {
                Image(systemName: "leaf.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .help("Vigil low battery mode is on")
                    .accessibilityLabel("Vigil low battery mode is on")
            }
            Spacer()
            settingsMenu
        }
        .padding(.horizontal, Self.inset)
        .padding(.vertical, 10)
    }

    /// Deep configuration lives in the single settings window.
    private var settingsMenu: some View {
        Button {
            gearAnchor.popUp(PanelMenus.gear(
                openSettings: openSettings,
                quit: { NSApplication.shared.terminate(nil) }
            ), aligned: .trailing)
        } label: {
            Image(systemName: "gearshape")
                .font(.body)
                .frame(minWidth: 24, minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(PanelHoverStyle.control(held: gearAnchor.isOpen))
        .background(MenuAnchorView(anchor: gearAnchor))
        .fixedSize()
        .help("Settings")
        .accessibilityLabel("Settings")
        .accessibilityAddTraits(.isButton)
    }

    // MARK: - Headline (the thread disclosure) and awake line

    private var attentionGroups: [ThreadGroup] {
        ThreadGroups.attention(store.threads)
    }

    private func headline(_ counts: AttentionCounts, now: Date) -> PanelHeadline {
        PanelHeadline.make(
            counts: counts,
            health: store.health,
            readProblem: store.readProblem,
            // All accounts off is a choice, not a missing setup, so it never reads as "Getting started".
            hasUsageSource: settings.allAccountsOff
                || UsageRefresh.hasVisibleSource(codex: usageStore, claude: [claudeUsageStore, settings.claude2Store], antigravity: settings.antigravityStore,
                                                 devin: settings.devinStore),
            now: now
        )
    }

    private func headlineBlock(_ counts: AttentionCounts, kind: PanelHeadline.Kind, canExpand: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            TimedStatus(clock: store.relativeTime) { now in
                headlineButton(headline(counts, now: now), canExpand: canExpand)
            }
            if kind == .notFound {
                PanelActionButton(title: "Check Again") { store.pollNow() }
                    .help("Look for T3’s database again")
                    .accessibilityLabel("Check again for T3")
                    .padding(.leading, Self.textLeading - 4)
            }
            if kind == .gettingStarted {
                gettingStartedChecklist
            }
            TimedStatus(clock: store.relativeTime) { now in
                awakeMenu(now: now)
            }
            .padding(.top, Self.awakeGap)
            // Always mounted so its reveal moves the panel edge; hidden, it takes no keys or focus.
            CustomHoldRow(
                panelShown: presentation.isShown && presentation.showsCustomHold,
                start: { hold in
                    store.hold = hold
                    setCustomHold(shown: false)
                },
                cancel: { setCustomHold(shown: false) }
            )
            .padding(.leading, Self.textLeading)
            .modifier(PanelRowReveal(progress: presentation.showsCustomHold ? 1 : 0))
            .disabled(!presentation.showsCustomHold)
            .accessibilityHidden(!presentation.showsCustomHold)
            ClosedLidLines(controller: store.closedLid)
                .padding(.leading, Self.textLeading)
            AgentSleepRow(store: store, releaseSleep: store.releaseSleep)
                .padding(.leading, Self.textLeading)
            KeepAwakeNotes(store: store, releaseSleep: store.releaseSleep, panelShown: presentation.isShown,
                           detailSelection: $detailSelection)
                .padding(.leading, Self.textLeading)
        }
        .padding(.horizontal, Self.inset)
        .padding(.bottom, 4)
    }

    /// Leading offset of the text column from the panel inset.
    static var textLeading: CGFloat { iconColumn + iconGap }

    @ViewBuilder
    private func headlineButton(_ headline: PanelHeadline, canExpand: Bool) -> some View {
        if !canExpand {
            // Nothing to disclose: static text, not a dimmed disabled button.
            headlineLabel(headline, canExpand: false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel([headline.title, headline.detail].compactMap { $0 }.joined(separator: ", "))
                .accessibilityFocused($headlineFocused)
        } else {
            Button {
                // One clipped height reveal with the chevron on the same curve; no stagger.
                withAnimation(reduceMotion ? nil : PanelMotion.reveal) { showsThreads.toggle() }
                if !showsThreads { headlineFocused = true }
            } label: {
                headlineLabel(headline, canExpand: true)
            }
            .buttonStyle(PanelHoverStyle.row(outset: Self.headlineOutset))
            .focusable()
            .focused($headlineKeyboardFocused)
            .focusEffectDisabled()
            .overlay {
                ShortcutFocusRing(visible: presentation.isShown && presentation.openedByShortcut && headlineKeyboardFocused)
            }
            .accessibilityLabel([headline.title, headline.detail].compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(showsThreads ? "expanded" : "collapsed")
            .accessibilityHint("Shows the agents that need you")
            .accessibilityFocused($headlineFocused)
        }
    }

    private func headlineLabel(_ headline: PanelHeadline, canExpand: Bool) -> some View {
            HStack(alignment: .center, spacing: Self.iconGap) {
                Image(systemName: headline.symbol)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(headline.tint.color)
                    .frame(width: Self.iconColumn)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline.title)
                        .font(.title2.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.numericText(value: Double(headline.count)))
                        .animation(valueMotion ? PanelMotion.spring : nil, value: headline.count)
                        // A different status is a replacement, not a count change.
                        .id(headline.symbol)
                    if let detail = headline.detail {
                        Text(detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 4)
                if canExpand {
                    Image(systemName: "chevron.right")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showsThreads ? 90 : 0))
                        .accessibilityHidden(true)
                }
            }
            .padding(.top, 2)
            .contentShape(Rectangle())
    }

    private var gettingStartedChecklist: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("T3 · not found", systemImage: "circle")
            Label("Codex · not found", systemImage: "circle")
            Label("Claude Code · not found", systemImage: "circle")
            Label("Antigravity · not found", systemImage: "circle")
            Label("Devin · not found", systemImage: "circle")
            Text("Vigil only reads these sources; it never changes them.")
                .font(.caption)
                .foregroundStyle(.tertiary)
            PanelActionButton(title: "Check Again") {
                store.pollNow()
                UsageRefresh.checkAgain(codex: usageStore, claude: [claudeUsageStore, settings.claude2Store], antigravity: settings.antigravityStore,
                                        devin: settings.devinStore)
            }
            .help("Look for T3, codex, Claude Code, agy and Devin again")
            .accessibilityLabel("Check again for T3 and usage accounts")
            .padding(.leading, -4)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.leading, Self.textLeading)
    }

    /// Opens or closes the inline Custom… row with the panel's reveal; immediate under Reduce Motion.
    private func setCustomHold(shown: Bool) {
        withAnimation(reduceMotion ? nil : PanelMotion.reveal) { presentation.showsCustomHold = shown }
    }

    /// The text-only awake line: the right-now keep-awake menu (1.0c). It only sets the 1.0a
    /// hold; nothing chosen here is persisted.
    private func awakeMenu(now: Date) -> some View {
        let failed = store.powerAssertion.failure != nil
        let text = AwakeLine.text(
            decision: store.keepAwakeDecision,
            failed: failed,
            now: now, hold: store.hold,
            staleWork: KeepAwakePolicy.hasStaleWork(threads: store.threads, now: now)
        )
        let hint = AwakeLine.hint(releaseSleep: settings.closedLidProtection && settings.sleepOnLidClosedRelease,
                                  afterWorkSleep: settings.sleepWhenAgentsFinish)
        // A full-width row (B47) whose text starts in the text column; +15 and ↩ stay pinned trailing.
        return HStack(spacing: 10) {
            Button {
                awakeAnchor.popUp(PanelMenus.rightNow(
                    store: store, presets: settings.holdPresets,
                    custom: { setCustomHold(shown: true) }
                ), aligned: .leading)
            } label: {
                HStack(spacing: 4) {
                    if failed {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    Text(text)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .font(.callout)
                .foregroundStyle(failed ? Color.red : Color.secondary)
                .frame(minHeight: PanelHoverStyle.controlMinSize)
                // The menu opens under the text, as before.
                .background(MenuAnchorView(anchor: awakeAnchor))
                .padding(.leading, Self.textLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PanelHoverStyle.row(
                outset: CGSize(width: PanelHoverStyle.rowOutset.width, height: 0), held: awakeAnchor.isOpen
            ))
            .help("\(text). \(store.keepAwakeDisplayLine). \(hint)")
            .accessibilityLabel("Keep awake")
            .accessibilityValue("\(text). \(store.keepAwakeDisplayLine)")
            .accessibilityHint(hint)
            if case .until = store.hold {
                Button { store.extendHold(by: 900) } label: {
                    Text("+15 min")
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PanelHoverStyle.control())
                .fixedSize()
                .accessibilityLabel("Add 15 minutes")
                Button { store.hold = .automatic } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PanelHoverStyle.control())
                .fixedSize()
                .help("Return to Automatic")
                .accessibilityLabel("Return to Automatic")
            }
        }
        .font(.callout)
    }

    // MARK: - Thread list

    @Environment(\.panelValueMotion) private var valueMotion

    /// The thread list at its natural height, clipped to 0 while collapsed so the disclosure
    /// animates one height (and the panel edge with it) rather than inserting rows.
    private func threadReveal(_ groups: [ThreadGroup]) -> some View {
        threadList(groups)
            .modifier(PanelRowReveal(progress: showsThreads ? 1 : 0, fades: false))
            .accessibilityHidden(!showsThreads)
            .allowsHitTesting(showsThreads)
            // Collapsed rows are out of the Tab order too.
            .disabled(!showsThreads)
    }

    private func threadList(_ groups: [ThreadGroup]) -> some View {
        let clock = showsThreads ? store.relativeTime : nil
        // Every row keeps the chevron's width when any row has one, so ages line up.
        let reservesChevron = groups.contains { !$0.children.isEmpty }
        let rows = VStack(spacing: 0) {
            ForEach(groups) { group in
                if group.children.isEmpty {
                    ThreadRowView(row: group, reservesChevron: reservesChevron, clock: clock)
                } else {
                    let expanded = expandedGroups.contains(group.id)
                    Button {
                        withAnimation(reduceMotion ? nil : PanelMotion.reveal) {
                            if expanded { expandedGroups.remove(group.id) } else { expandedGroups.insert(group.id) }
                        }
                    } label: {
                        ThreadRowView(row: group, expanded: expanded, clock: clock)
                            .contentShape(Rectangle())
                    }
                    // The row draws its own panel insets; the highlight sits 10pt in from each edge,
                    // with no vertical outset so adjacent 40pt rows never overlap.
                    .buttonStyle(PanelHoverStyle.row(outset: CGSize(width: PanelHoverStyle.rowOutset.width - Self.inset, height: 0)))
                    .accessibilityHint("Shows its agents")
                    // Always mounted so expanding rolls the rows (and the panel edge) like the list.
                    VStack(spacing: 0) {
                        ForEach(group.children) {
                            ThreadRowView(row: $0, isChild: true, reservesChevron: reservesChevron, clock: expanded ? clock : nil)
                        }
                    }
                    .modifier(PanelRowReveal(progress: expanded ? 1 : 0))
                    .accessibilityHidden(!expanded)
                    .allowsHitTesting(expanded)
                    .disabled(!expanded)
                }
            }
        }
        .padding(.bottom, 6)
        return Self.cappedScroll(rows, maxHeight: CGFloat(Self.visibleThreadRows) * Self.threadRowHeight + 6)
    }

    /// One scroll container, as tall as its content up to `maxHeight`, then it scrolls. Its height
    /// follows the rows' reveal, so growing past the cap never swaps containers or jumps the edge.
    static func cappedScroll(_ content: some View, maxHeight: CGFloat) -> some View {
        ScrollView { content }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: maxHeight)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Headline copy

/// The headline's primary status and detail (1.0b §2): waiting first, then working, unknown,
/// then "All quiet"; T3 failures and the first-launch state take over the headline.
struct PanelHeadline: Equatable {
    enum Kind: Equatable {
        case threads
        case allQuiet
        case reading
        case notFound
        case unreadable
        case gettingStarted
    }

    enum Tint: Equatable {
        case needsYou
        case failure
        case neutral

        var color: Color {
            switch self {
            case .needsYou: .orange
            case .failure: .red
            case .neutral: .secondary
            }
        }
    }

    let kind: Kind
    let symbol: String
    let tint: Tint
    let title: String
    let detail: String?
    /// The number in the title, for its numeric transition; 0 when the title has none.
    var count = 0

    static func make(
        threads: [ThreadSummary],
        health: ReadHealth,
        readProblem: T3ReadProblem?,
        hasUsageSource: Bool,
        now: Date = Date()
    ) -> PanelHeadline {
        make(counts: AttentionCounts(threads), health: health, readProblem: readProblem, hasUsageSource: hasUsageSource, now: now)
    }

    static func make(counts: AttentionCounts, health: ReadHealth, readProblem: T3ReadProblem?,
                     hasUsageSource: Bool, now: Date) -> PanelHeadline {
        switch health {
        case .ok(let at):
            return healthy(counts, updated: "T3 updated \(age(at, now: now)) ago")
        case .stale(let lastGood, let error):
            let lastGoodText = "last good \(age(lastGood, now: now)) ago"
            if readProblem == .notFound {
                return PanelHeadline(kind: .notFound, symbol: "questionmark.circle", tint: .neutral, title: "T3 not found",
                                     detail: "Looked for ~/.t3/…/statev2.sqlite or state.sqlite · \(lastGoodText)")
            }
            return PanelHeadline(kind: .unreadable, symbol: "exclamationmark.triangle.fill", tint: .failure,
                                 title: "Can’t read T3", detail: "\(error) · \(lastGoodText)")
        case .unavailable(let error):
            switch readProblem {
            case nil:
                return PanelHeadline(kind: .reading, symbol: "hourglass", tint: .neutral, title: "Reading T3…", detail: nil)
            case .notFound?:
                if !hasUsageSource {
                    return PanelHeadline(kind: .gettingStarted, symbol: "flame", tint: .neutral, title: "Getting started", detail: nil)
                }
                return PanelHeadline(kind: .notFound, symbol: "questionmark.circle", tint: .neutral, title: "T3 not found",
                                     detail: "Looked for ~/.t3/…/statev2.sqlite or state.sqlite")
            case .unreadable?:
                return PanelHeadline(kind: .unreadable, symbol: "exclamationmark.triangle.fill", tint: .failure,
                                     title: "Can’t read T3", detail: error)
            }
        }
    }

    private static func healthy(_ counts: AttentionCounts, updated: String) -> PanelHeadline {
        func threads(_ count: Int) -> String { count == 1 ? "1 agent" : "\(count) agents" }
        func detail(_ parts: [(Int, String)]) -> String {
            (parts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" } + [updated]).joined(separator: " · ")
        }
        if counts.waiting > 0 {
            return PanelHeadline(kind: .threads, symbol: "exclamationmark.circle.fill", tint: .needsYou,
                                 title: "\(threads(counts.waiting)) need\(counts.waiting == 1 ? "s" : "") you",
                                 detail: detail([(counts.working, "working"), (counts.unknown, "unknown")]),
                                 count: counts.waiting)
        }
        if counts.working > 0 {
            return PanelHeadline(kind: .threads, symbol: "bolt.fill", tint: .neutral,
                                 title: "\(threads(counts.working)) working",
                                 detail: detail([(counts.unknown, "unknown")]), count: counts.working)
        }
        if counts.unknown > 0 {
            return PanelHeadline(kind: .threads, symbol: "questionmark.circle", tint: .neutral,
                                 title: "\(threads(counts.unknown)) unknown", detail: updated, count: counts.unknown)
        }
        return PanelHeadline(kind: .allQuiet, symbol: "flame", tint: .neutral, title: "All quiet",
                             detail: "No active agents · \(updated)")
    }

    private static func age(_ date: Date, now: Date) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(date)))
        return seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m"
    }
}

// MARK: - Awake line copy

/// The awake line's short text from the 1.0a structured decision. Releasing never claims to
/// force sleep; a failed assertion is an error, never inferred success.
enum AwakeLine {
    /// `staleWork`: confirmed work has run over 6 h (e.g. a turn left running by a T3 crash); it still holds.
    static func text(decision: KeepAwakeDecision, failed: Bool, now: Date, hold: KeepAwakeHold = .automatic,
                     staleWork: Bool = false) -> String {
        if case .until(let until) = hold, decision.release != .agentSleep {
            if failed { return "Hold failed · \(left(until, now))" }
            let status = decision.hold ? "Awake" : "Hold paused"
            return "\(status) · \(left(until, now))"
        }
        if failed { return "Couldn’t keep Mac awake" }
        switch decision.reason {
        case .manual:
            return "Keeping Mac awake · until you stop"
        case .untilLidOpens:
            return "Keeping Mac awake · until lid opens"
        case .timed(let until):
            return "Keeping Mac awake · \(left(until, now))"
        case .working:
            return staleWork ? "Keeping Mac awake · working for over 6 h — check T3" : "Keeping Mac awake"
        case .stopGrace(let until, let waiting):
            return "Keeping Mac awake · \(waiting ? "waiting on you" : "agents stopped"), \(left(until, now))"
        case .unknownRetry(let until):
            return "Keeping Mac awake · tracking lost, \(left(until, now))"
        case .unrecognisedState(_, let until):
            return "Keeping Mac awake · unrecognised state, \(left(until, now))"
        case nil:
            break
        }
        switch decision.release {
        case .agentSleep:
            return "Sleep allowed · requested by agent"
        case .batteryCutoff(let percent):
            return "Mac can sleep · battery \(percent)%"
        case .holdPausedByCutoff(let percent):
            return "Mac can sleep · battery \(percent)%, hold paused"
        case .stopGraceExpired:
            return "Sleep allowed · grace ended"
        case .unknownExpired:
            return "Sleep allowed · tracking lost"
        case .unrecognisedExpired:
            return "Sleep allowed · unrecognised state"
        case .allIdle, .noData, nil:
            return "Sleep allowed"
        }
    }

    /// The awake menu's help and accessibility hint; CL6 changes it while release sleep is on.
    static func hint(releaseSleep: Bool, afterWorkSleep: Bool = false) -> String {
        switch (releaseSleep, afterWorkSleep) {
        case (true, true):
            "With the lid closed, Vigil puts the Mac to sleep when it lets go. With it open, it does so once agents finish and the screen is off."
        case (false, true):
            "When agents finish and the screen is off, Vigil puts the Mac to sleep."
        case (true, false):
            "With the lid closed, Vigil puts the Mac to sleep when it lets go. Other apps may still keep it awake while the lid is open."
        case (false, false):
            "Other apps may hold their own assertions; releasing Vigil does not force sleep."
        }
    }

    static func sleepFailure(_ code: Int32) -> String {
        "Couldn’t put the Mac to sleep (IOKit error \(code))"
    }

    /// Whole minutes left, rounded up so the line never reads "0m left" while still holding.
    static func left(_ until: Date, _ now: Date) -> String {
        let seconds = until.timeIntervalSince(now)
        guard seconds > 0 else { return "ending" }
        return "\(Int((seconds / 60).rounded(.up)))m left"
    }
}

// MARK: - Thread row

/// One expanded thread: two lines, 40 pt at the default text size, in the shared icon column.
/// A parent shows its working "N agents" and, when its agents are listed, a disclosure chevron (B50).
public struct ThreadRowView: View {
    public let thread: ThreadSummary
    let row: ThreadGroup
    let isChild: Bool
    /// Non-nil when the row discloses its agents.
    let expanded: Bool?
    /// Keeps the chevron's width on rows without one, so ages align with parent rows.
    let reservesChevron: Bool
    private let clock: RelativeTimeClock?

    public init(thread: ThreadSummary) {
        self.init(row: ThreadGroups.leaf(thread))
    }

    init(row: ThreadGroup, isChild: Bool = false, expanded: Bool? = nil, reservesChevron: Bool = false,
         clock: RelativeTimeClock? = nil) {
        self.clock = clock
        self.thread = row.thread
        self.row = row
        self.isChild = isChild
        self.expanded = expanded
        self.reservesChevron = reservesChevron
    }

    private var agents: String? {
        let count = row.shownAgentCount
        return count > 0 ? "\(count) agent\(count == 1 ? "" : "s")" : nil
    }

    public var body: some View {
        let text = ThreadRowText(row, isChild: isChild, now: clock?.now ?? Date())
        let needsYou = if case .needsYou = row.rollup { true } else { false }
        HStack(alignment: .firstTextBaseline, spacing: PanelView.iconGap) {
            Image(systemName: text.symbol)
                .font(.callout.weight(.semibold))
                .foregroundStyle(needsYou ? Color.orange : Color.secondary)
                .frame(width: PanelView.iconColumn)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(thread.title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)
                    Spacer(minLength: 8)
                    if let age = text.age {
                        Text(age)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    if expanded != nil || reservesChevron {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded == true ? 90 : 0))
                            .opacity(expanded == nil ? 0 : 1)
                            .accessibilityHidden(true)
                    }
                }
                HStack(alignment: .firstTextBaseline) {
                    Text(text.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)
                    if let agents {
                        Spacer(minLength: 8)
                        HStack(spacing: 3) {
                            Image(systemName: "person.2")
                            Text(agents)
                        }
                        .fixedSize()
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: PanelView.threadRowHeight)
        .padding(.leading, PanelView.inset + (isChild ? PanelView.textLeading : 0))
        .padding(.trailing, PanelView.inset)
        .help("\(thread.title) — \(text.secondary)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(thread.title)
        .accessibilityValue([text.secondary, agents, text.spokenAge, expanded.map { $0 ? "expanded" : "collapsed" }]
            .compactMap { $0 }.joined(separator: ", "))
    }
}

/// A thread row's glyph and words. Uncorroborated work and unknown states say so in words and
/// use their own glyphs, never the confirmed-working bolt.
struct ThreadRowText: Equatable {
    let symbol: String
    let secondary: String
    let age: String?

    init(_ thread: ThreadSummary, now: Date = Date()) {
        self.init(ThreadGroups.leaf(thread), now: now)
    }

    /// A row with its agents folded in (B50); an idle agent under a parent reads "Done".
    init(_ row: ThreadGroup, isChild: Bool = false, now: Date = Date()) {
        let thread = row.thread
        let project = thread.displayProject
        func elapsed(_ date: Date) -> String { ThreadSummary.formatTimeInterval(max(0, now.timeIntervalSince(date))) }
        switch row.rollup {
        case .needsYou(let reason, let since):
            symbol = "exclamationmark.circle.fill"
            secondary = "\(project) · \(reason ?? Self.waitingReasons(thread))"
            age = "seen \(elapsed(since))"
        case .working where thread.isConfirmedWorking:
            symbol = "bolt.fill"
            // B13: confirmed only by background work, with no running turn.
            secondary = "\(project) · \(thread.runtimeStatus == "running" ? "Working" : "Running in background")"
            age = thread.runningSince.map(elapsed)
        case .working:
            symbol = "diamond"
            // An idle thread is working only by its agent row; its session is not the problem.
            let why = thread.state != .working ? "agent row only"
                : thread.runtimeStatus == "stopped" ? "session stopped" : "session unavailable"
            secondary = "\(project) · Working unconfirmed: \(why)"
            age = nil
        case .waitingOnAgents(let count, let confirmed, let since):
            symbol = confirmed ? "bolt.fill" : "hourglass"
            secondary = "\(project) · Waiting on \(count) agent\(count == 1 ? "" : "s")"
            age = since.map(elapsed)
        case .unknown(let reason):
            symbol = "questionmark.circle"
            let prefix = "unrecognised turn state: "
            let short = reason.hasPrefix(prefix) ? String(reason.dropFirst(prefix.count)) : reason
            secondary = "\(project) · Unknown: \(short)"
            age = nil
        case .idle:
            symbol = isChild ? "checkmark.circle" : "circle"
            secondary = "\(project) · \(isChild ? "Done" : "Idle")"
            age = nil
        }
    }

    var spokenAge: String? {
        guard let age else { return nil }
        return age.hasPrefix("seen ") ? "waiting \(age.dropFirst(5))" : "working for \(age)"
    }

    private static func waitingReasons(_ thread: ThreadSummary) -> String {
        var reasons: [String] = []
        if thread.pendingApprovalCount > 0 {
            reasons.append("\(thread.pendingApprovalCount) approval\(thread.pendingApprovalCount == 1 ? "" : "s")")
        }
        if thread.pendingUserInputCount > 0 { reasons.append("Needs your reply") }
        if thread.hasActionableProposedPlan { reasons.append("Plan to review") }
        return reasons.isEmpty ? "Needs you" : reasons.joined(separator: ", ")
    }
}

/// Observe both warnings directly; the store does not republish controller changes.
private struct ClosedLidLines: View {
    @ObservedObject var controller: ClosedLidController

    var body: some View {
        if controller.state.needsAttention, let line = controller.state.displayLine {
            Text(line)
                .font(.caption)
                .foregroundStyle(Color.orange)
        }
        if controller.restoreFailed {
            Text(ClosedLidController.restoreFailedLine)
                .font(.caption)
                .foregroundStyle(Color.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
