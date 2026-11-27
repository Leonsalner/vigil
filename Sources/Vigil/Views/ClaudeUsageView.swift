import SwiftUI

/// One Claude account: header, B rows, model limits per the setting, and pause/retry (1.0b).
/// Popups and history use the store's own account slot, so the two accounts never share them.
struct ClaudeAccountBlock: View {
    @ObservedObject var store: ClaudeUsageStore
    let modelLimits: ClaudeModelLimitsSetting
    /// The header label: "claude"/"claude2", or "Claude · <nickname>".
    let name: String
    let now: Date
    var showsHighestUsed = false
    var detailSelection: Binding<QuotaDetailSelection?> = .constant(nil)
    var detailMaxHeight: CGFloat = 420
    /// The second account's folder as shown, for its login hint; nil when none is chosen.
    var folderText: String? = nil
    /// A fixed warning under the status line (same-login guard).
    var note: String?
    /// Anthropic's incident, appended to a failed refresh (PI1).
    var outage: String? = nil
    @State private var showsModels = false
    @AccessibilityFocusState private var modelToggleFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.panelValueMotion) private var valueMotion

    private var row: ClaudeUsageRow { store.row }
    /// A failed or paused refresh keeps the last values, dimmed (D4); cached values too.
    private var dimmed: Bool { row.failure != nil || store.isPausedAfterActivity || row.isCached }
    private var slot: String { store.account.rawValue }
    private var retryTitle: String { store.account == .claude ? "Retry Claude" : "Retry Claude 2" }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            UsageAccountHeader(name: name, isRefreshing: row.isRefreshing, provider: .claude)
                .help(metadata)

            if let snapshot = row.snapshot {
                let presentation = ClaudeModelLimitsPresentation.resolve(modelLimits, models: snapshot.models)
                let items = items(snapshot, presentation)
                if snapshot.reportsNoLimits {
                    Text("No limits reported").font(.callout).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(items) { item in
                            UsageWindowRow(
                                account: name, item: item, now: now, provider: "claude", slot: slot,
                                detailSelection: detailSelection,
                                evidence: store.history?.evidence(
                                    for: QuotaKey(provider: "claude", slot: slot, durationMinutes: item.window.durationMinutes, modelID: item.modelID),
                                    window: item.window
                                ) ?? .init(),
                                dimmed: dimmed
                            )
                        }
                        if case .textOnly = presentation {
                            modelText(snapshot)
                                .opacity(dimmed ? 0.55 : 1)
                        }
                    }
                }
            }

            status
            if let note {
                UsageStatusLine(text: note, symbol: "exclamationmark.triangle", isError: false) { EmptyView() }
            }
            if let note = highestUsedNote {
                Text(note.text).font(.caption).foregroundStyle(.secondary)
                    .opacity(dimmed ? 0.55 : 1)
                    .help(note.help)
                    .accessibilityLabel(note.text + ", " + note.help)
            }
        }
        // Cached → fresh: the caption fades out and the bars brighten together (none with Reduce Motion).
        .animation(valueMotion ? PanelMotion.reveal : nil, value: row.isCached)
        // Anchored to a 1pt bottom strip, not the block, so same-account clicks reach their rows.
        .background(alignment: .bottom) {
            Color.clear.frame(height: 1)
                .detailPopup(isPresented: QuotaDetailSelection.quotaPresented(provider: "claude", slot: slot, selection: detailSelection),
                              selection: detailSelection) {
                    QuotaAccountDetails(name: name, provider: .claude, entries: entries, selection: detailSelection, now: now, maxHeight: detailMaxHeight)
                }
        }
        .onChange(of: entries.map(\.key), initial: true) { _, keys in
            let kept = QuotaDetailSelection.retained(detailSelection.wrappedValue, provider: "claude", slot: slot, available: keys)
            if kept != detailSelection.wrappedValue { detailSelection.wrappedValue = kept }
        }
        .onDisappear {
            if detailSelection.wrappedValue?.quotaKey(provider: "claude", slot: slot) != nil { detailSelection.wrappedValue = nil }
        }
    }

    /// The same full-bar items the rows show; text-only and hidden models have none.
    var entries: [QuotaPaceDetailItem] {
        guard let snapshot = row.snapshot, !snapshot.reportsNoLimits else { return [] }
        let presentation = ClaudeModelLimitsPresentation.resolve(modelLimits, models: snapshot.models)
        return items(snapshot, presentation).map { item in
            let key = QuotaKey(provider: "claude", slot: slot, durationMinutes: item.window.durationMinutes, modelID: item.modelID)
            return QuotaPaceDetailItem(provider: "claude", slot: slot, item: item, now: now,
                                       evidence: store.history?.evidence(for: key, window: item.window) ?? .init(),
                                       scope: snapshot.models.first { $0.id == item.modelID }?.displayName,
                                       forecaster: store.history?.forecaster)
        }
    }

    var highestUsedNote: (text: String, help: String)? {
        guard showsHighestUsed else { return nil }
        let account = MenuBarInputAdapter.account(store, nickname: nil)
        guard let winner = MenuBarReadoutFormatter.highestUsed(account), case .model = winner.kind,
              let window = account.window(winner.kind) else { return nil }
        let retained = account.isRetained(window)
        let lastKnown = account.isDegraded || retained
        let text = "Highest used: \(winner.name) · \(lastKnown ? "last known " : "")\(MenuBarText.percent(winner.percent))"
        var details = [metadata]
        if retained { details.append("Retained from an earlier reading") }
        if account.previousAccount { details.append("Previous account’s data") }
        if account.isPaused { details.append("Paused after unexpected activity") }
        if let failure = account.failure { details.append(failure) }
        if lastKnown { details.append("Last known value") }
        return (text, details.joined(separator: "; "))
    }

    /// The account windows, then (Automatic / Full bars) each reported model window as a row.
    private func items(_ snapshot: ClaudeUsageSnapshot, _ presentation: ClaudeModelLimitsPresentation) -> [UsageWindowItem] {
        var items = [("fiveHour", "5 hours", snapshot.fiveHour), ("weekly", "Weekly", snapshot.weekly)].compactMap { id, label, window in
            window.map { UsageWindowItem(id: id, label: label, window: $0, retainedAge: retainedAge($0, snapshot), accountStale: store.isAccountStale) }
        }
        if case .fullBars(let models) = presentation {
            items += models.map {
                UsageWindowItem(id: "model-\($0.id)", label: "\($0.displayName) · weekly", window: $0.window,
                                retainedAge: retainedAge($0.window, snapshot), accountStale: store.isAccountStale, modelID: $0.id)
            }
        }
        return items
    }

    private func retainedAge(_ window: UsageWindow, _ snapshot: ClaudeUsageSnapshot) -> TimeInterval? {
        window.observedAt < snapshot.receivedAt ? store.age(of: window) : nil
    }

    /// Text only: a count disclosure over compact per-model values.
    private func modelText(_ snapshot: ClaudeUsageSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(reduceMotion ? nil : PanelMotion.reveal) { showsModels.toggle() }
                if !showsModels { modelToggleFocused = true }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.callout.weight(.semibold))
                        .rotationEffect(.degrees(showsModels ? 90 : 0))
                    Text("Model limits · \(snapshot.models.count)")
                    Spacer()
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            // 24pt label, 28pt highlight.
            .buttonStyle(PanelHoverStyle.row(outset: CGSize(width: PanelHoverStyle.rowOutset.width, height: 2)))
            .accessibilityLabel("Model limits, \(snapshot.models.count)")
            .accessibilityValue(showsModels ? "expanded" : "collapsed")
            .accessibilityFocused($modelToggleFocused)

            if showsModels {
                ForEach(snapshot.models) { model in
                    let age = retainedAge(model.window, snapshot)
                    HStack(spacing: 6) {
                        Text("\(model.displayName) · weekly")
                        AcceptedValueReader(value: AcceptedValue(
                            identity: "\(name)/model-\(model.id)", value: model.window.usedPercent,
                            isFresh: age == nil && !store.isAccountStale
                        )) { percent in
                            Text(UsageFormat.percent(percent)).monospacedDigit()
                                .contentTransition(.numericText(value: percent))
                        }
                        if let age {
                            Label("stale · \(UsageFormat.age(age))", systemImage: "clock.badge.exclamationmark")
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 18)
                    .help(UsageFormat.resetHelp(model.window))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(name), \(model.displayName) weekly")
                    .accessibilityValue([
                        UsageFormat.spokenPercent(model.window.usedPercent),
                        UsageFormat.spokenReset(model.window, now: now),
                        age.map { "stale \(UsageFormat.spokenAge($0))" } ?? (store.isAccountStale ? "stale" : "current"),
                    ].joined(separator: ", "))
                }
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        let age = store.age.map(UsageFormat.age)
        if store.isPausedAfterActivity {
            UsageStatusLine(text: "Paused after unexpected activity", symbol: "pause.circle", isError: false) {
                CooldownAware {
                    PanelActionButton(title: retryTitle) { store.refresh() }
                        .disabled(!store.canRefresh)
                        .help(store.canRefresh ? "Probe Claude again and resume automatic refresh" : "Wait a moment before retrying")
                }
            }
        } else if let failure = row.failure {
            let message = failure == .loginRequired && store.account == .claude2
                ? folderText.map { "Login required — run CLAUDE_CONFIG_DIR=\($0) claude and /login" } ?? failure.displayMessage
                : failure.displayMessage
            let reason = message + (outage.map { " · \($0)" } ?? "")
            let text = row.snapshot == nil
                ? reason
                : "Couldn’t refresh · \(reason)" + (age.map { " · \($0) ago" } ?? "")
            UsageStatusLine(text: text, symbol: "exclamationmark.triangle.fill", isError: true) {
                CooldownAware {
                    PanelActionButton(title: "Retry") { store.refresh() }
                        .disabled(!store.canRefresh)
                        .help(store.canRefresh ? "Refresh Claude again" : "Wait a moment before retrying")
                        .accessibilityLabel("Retry \(name)")
                }
            }
        } else if row.previousAccount {
            UsageStatusLine(text: "Previous account — stale" + (age.map { " · updated \($0) ago" } ?? ""), isError: false)
        } else if row.snapshot == nil {
            UsageStatusLine(text: "Reading usage…", symbol: "hourglass", isError: false) { EmptyView() }
        } else if row.isCached, let snapshot = row.snapshot {
            UsageStatusLine(text: UsageFormat.cachedStatus(snapshot.receivedAt, now: now, refreshing: row.isRefreshing), isError: false)
        } else if store.isAccountStale, let age {
            UsageStatusLine(text: "Updated \(age) ago", isError: false)
        }
    }

    private var metadata: String {
        guard let snapshot = row.snapshot else { return "Claude Code usage (experimental) · No successful refresh · Account: \(slot)" }
        let time = snapshot.receivedAt.formatted(date: .omitted, time: .shortened)
        // No ticking age, so the tooltip stays put between refreshes.
        return "\(snapshot.source) · \(time) · Account: \(slot)"
    }
}

/// The usage section: only accounts that are set up, the single "Refresh usage" control (B28),
/// and the round 13 note when no usage source is set up.
struct UsageSection: View {
    @ObservedObject var codex: CodexUsageStore
    @ObservedObject var claude: ClaudeUsageStore
    /// The optional second Claude account; shown only while its setting is on and it is set up.
    @ObservedObject var claude2: ClaudeUsageStore
    @ObservedObject var antigravity = AntigravityUsageStore(clock: { .now }, probe: { throw AntigravityUsageError.executableUnavailable })
    @ObservedObject var devin = DevinUsageStore(read: { _ in .notSetUp })
    let modelLimits: ClaudeModelLimitsSetting
    var nicknames: [AccountRef: String] = [:]
    var claude2Folder: String? = nil
    /// T3 is also missing: the panel is in its "Getting started" state.
    var gettingStarted = false
    /// Every account is turned off in Settings › Accounts (CA3).
    var allAccountsOff = false
    var openSettings: @MainActor () -> Void = {}
    var showsHighestUsed = false
    var showsClaude2HighestUsed = false
    var detailSelection: Binding<QuotaDetailSelection?> = .constant(nil)
    var detailMaxHeight: CGFloat = 420
    /// Provider status pages (PI1); the default is inert and shows nothing.
    @ObservedObject var providerStatus: ProviderStatusStore = .inert
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var claudeStores: [ClaudeUsageStore] { [claude, claude2] }

    var body: some View { content(reduceMotion: reduceMotion) }

    @ViewBuilder
    func content(reduceMotion: Bool) -> some View {
        let visibleCodex = CodexAccountID.allCases.filter { codex.availability($0).isVisible }
        let showsClaude = claude.availability.isVisible
        let showsClaude2 = claude2.availability.isVisible
        let hasSource = !visibleCodex.isEmpty || showsClaude || showsClaude2 || antigravity.availability.isVisible || devin.availability.isVisible
        TimelineView(.periodic(from: .now, by: 30)) { context in
            // 8 pt ties the section header to its first account; accounts stay 16 pt apart.
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Usage")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if hasSource { refreshButton(reduceMotion: reduceMotion) }
                }
                if hasSource {
                    VStack(alignment: .leading, spacing: 16) {
                        let openAI = providerStatus.incident(.openAI)
                        let anthropic = providerStatus.incident(.anthropic)
                        ForEach(visibleCodex) { account in
                            CodexAccountBlock(store: codex, account: account, name: label(AccountRef(account)), now: context.date,
                                              detailSelection: detailSelection, detailMaxHeight: detailMaxHeight,
                                              outage: openAI.map { ProviderStatusText.reports(.openAI, $0.reading.severity) })
                        }
                        if let openAI, !visibleCodex.isEmpty {
                            ProviderIncidentLine(provider: .openAI, snapshot: openAI, now: context.date)
                        }
                        if showsClaude {
                            ClaudeAccountBlock(store: claude, modelLimits: modelLimits, name: label(.claude), now: context.date,
                                               showsHighestUsed: showsHighestUsed, detailSelection: detailSelection, detailMaxHeight: detailMaxHeight,
                                               outage: anthropic.map { ProviderStatusText.reports(.anthropic, $0.reading.severity) })
                        }
                        if showsClaude2 {
                            ClaudeAccountBlock(store: claude2, modelLimits: modelLimits, name: label(.claude2), now: context.date,
                                               showsHighestUsed: showsClaude2HighestUsed, detailSelection: detailSelection,
                                               detailMaxHeight: detailMaxHeight, folderText: claude2Folder,
                                               note: ClaudeUsageRow.isSameLogin(claude.row, claude2.row)
                                                   ? "Same login as Claude — check the folder" : nil,
                                               outage: anthropic.map { ProviderStatusText.reports(.anthropic, $0.reading.severity) })
                        }
                        if antigravity.availability.isVisible {
                            AntigravityAccountBlock(store: antigravity, name: label(.antigravity), now: context.date,
                                                    detailSelection: detailSelection, detailMaxHeight: detailMaxHeight)
                        }
                        if devin.availability.isVisible {
                            DevinAccountBlock(store: devin, name: label(.devin), now: context.date,
                                              detailSelection: detailSelection, detailMaxHeight: detailMaxHeight)
                        }
                        if let anthropic, showsClaude || showsClaude2 {
                            ProviderIncidentLine(provider: .anthropic, snapshot: anthropic, now: context.date)
                        }
                    }
                } else {
                    UsageStatusLine(
                        text: Self.emptyText(gettingStarted: gettingStarted, allAccountsOff: allAccountsOff),
                        symbol: "info.circle",
                        isError: false
                    ) {
                        if allAccountsOff {
                            PanelActionButton(title: "Settings…", action: openSettings)
                        } else {
                            PanelActionButton(title: "Check Again") { UsageRefresh.checkAgain(codex: codex, claude: claudeStores, antigravity: antigravity, devin: devin) }
                            .help("Look for codex, Claude Code, agy and Devin again")
                            .accessibilityLabel("Check again for usage accounts")
                        }
                    }
                }
            }
        }
    }

    /// The usage section's note when no account is shown.
    static func emptyText(gettingStarted: Bool, allAccountsOff: Bool) -> String {
        if allAccountsOff { return "Turn on an account in Settings" }
        return gettingStarted
            ? "Usage appears once codex, Claude Code, agy or Devin is set up."
            : "No usage found. Vigil reads usage locally from codex, Claude Code, agy and Devin when they are installed."
    }

    private func label(_ account: AccountRef) -> String {
        AccountNickname.headerLabel(for: account, nickname: nicknames[account])
    }

    /// Re-evaluated every second so the control enables at the 15 s cooldown boundary rather
    /// than waiting for the 30 s value tick.
    private func refreshButton(reduceMotion: Bool) -> some View {
        CooldownAware {
            let reason = UsageRefresh.disabledReason(codex: codex, claude: claudeStores, antigravity: antigravity, devin: devin)
            PanelActionButton(title: "Refresh", systemImage: "arrow.clockwise",
                              enableAnimation: reduceMotion ? nil : .easeOut(duration: 0.25)) {
                UsageRefresh.userInitiated(codex: codex, claude: claudeStores, antigravity: antigravity, devin: devin)
            }
            .disabled(reason != nil)
            .help(reason ?? "Refresh eligible accounts")
            .accessibilityLabel(reason ?? "Refresh usage")
            .accessibilityHint(reason ?? "")
        }
    }
}
