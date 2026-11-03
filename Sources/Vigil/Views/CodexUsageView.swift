import SwiftUI

/// One Codex account: header, B rows and its account-level status (1.0b).
struct CodexAccountBlock: View {
    @ObservedObject var store: CodexUsageStore
    let account: CodexAccountID
    /// The header label: the raw id, or "Codex · <nickname>".
    let name: String
    let now: Date
    var detailSelection: Binding<QuotaDetailSelection?> = .constant(nil)
    var detailMaxHeight: CGFloat = 420
    /// OpenAI's incident, appended to a failed refresh (PI1).
    var outage: String? = nil
    @Environment(\.panelValueMotion) private var valueMotion

    private var row: CodexUsageRow { store.row(for: account) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            UsageAccountHeader(
                name: name,
                isRefreshing: row.isRefreshing,
                provider: .codex, bankedResets: row.snapshot?.bankedResets, showsBankedResets: true,
                bankedStale: store.isAccountStale(account), bankedAge: store.age(account), now: now,
                ticketSlot: account.rawValue, atRiskLimits: atRiskLimits, detailSelection: detailSelection,
                badge: store.reportsSameAccount ? "Same account" : nil
            )
            .help(metadata)
            if let snapshot = row.snapshot {
                let items = items(snapshot)
                if items.isEmpty {
                    Text("No limits reported").font(.callout).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(items) { item in
                            UsageWindowRow(
                                account: name, item: item, now: now, provider: "codex", slot: account.rawValue,
                                detailSelection: detailSelection,
                                evidence: store.history?.evidence(
                                    for: QuotaKey(provider: "codex", slot: account.rawValue, durationMinutes: item.window.durationMinutes),
                                    window: item.window
                                ) ?? .init(),
                                // A failed refresh keeps the last values, dimmed (D4); cached values too.
                                dimmed: row.failure != nil || row.isCached
                            )
                        }
                    }
                }
            }
            CLIResetPromptLine(controller: store.cliResets, account: account)
            status
            if let resetStatus = store.resetStatus[account] { ResetStatusLine(status: resetStatus) }
        }
        // Cached → fresh: the caption fades out and the bars brighten together (none with Reduce Motion).
        .animation(valueMotion ? PanelMotion.reveal : nil, value: row.isCached)
        // One presenter for this account: the reset ticket or any of its quotas. It hangs off a
        // 1pt strip at the block's bottom edge: a click on a popover's own anchor only closes it,
        // so anchoring to the whole block swallowed same-account clicks (log, 2026-10-27).
        .background(alignment: .bottom) {
            Color.clear.frame(height: 1)
                .detailPopup(isPresented: QuotaDetailSelection.accountPresented(provider: "codex", slot: account.rawValue, selection: detailSelection),
                              selection: detailSelection) {
                    if detailSelection.wrappedValue == .ticket(account.rawValue) {
                        CodexResetDetails(store: store, account: account, name: name, now: now, maxHeight: min(310, detailMaxHeight),
                                          atRiskLimits: atRiskLimits, onUse: confirmUse)
                            .escapeCloses(detailSelection)
                    } else {
                        QuotaAccountDetails(name: name, provider: .codex, entries: entries, selection: detailSelection, now: now, maxHeight: detailMaxHeight)
                    }
                }
        }
        .onChange(of: entries.map(\.key), initial: true) { _, keys in
            let kept = QuotaDetailSelection.retained(detailSelection.wrappedValue, provider: "codex", slot: account.rawValue, available: keys)
            if kept != detailSelection.wrappedValue { detailSelection.wrappedValue = kept }
        }
        .onChange(of: row.snapshot?.bankedResets?.count == 0) { _, hidden in
            if hidden, detailSelection.wrappedValue == .ticket(account.rawValue) { detailSelection.wrappedValue = nil }
        }
        .onDisappear {
            if detailSelection.wrappedValue?.belongs(provider: "codex", slot: account.rawValue) == true { detailSelection.wrappedValue = nil }
        }
    }

    /// Closes the details, then asks; the store rechecks the target before anything is sent.
    private func confirmUse() {
        guard case .available(let request) = store.resetAvailability(account) else { return }
        let priorUnknown = store.resetStatus[account]?.report?.isUnknown == true
        detailSelection.wrappedValue = nil
        ResetConfirmation.present(name: name, request: request, priorUnknown: priorUnknown) { [store] in
            store.useReset(request)
        }
    }

    private var entries: [QuotaPaceDetailItem] {
        guard let snapshot = row.snapshot else { return [] }
        return items(snapshot).map { item in
            let key = QuotaKey(provider: "codex", slot: account.rawValue, durationMinutes: item.window.durationMinutes)
            return QuotaPaceDetailItem(provider: "codex", slot: account.rawValue, item: item, now: now,
                                       evidence: store.history?.evidence(for: key, window: item.window) ?? .init(),
                                       forecaster: store.history?.forecaster)
        }
    }

    private var atRiskLimits: [String] {
        entries.compactMap { $0.pace.isAtRisk ? $0.item.label : nil }
    }

    private func items(_ snapshot: CodexUsageSnapshot) -> [UsageWindowItem] {
        [("fiveHour", "5 hours", snapshot.fiveHour), ("weekly", "Weekly", snapshot.weekly)].compactMap { id, label, window in
            guard let window else { return nil }
            let retained = window.observedAt < snapshot.receivedAt
            return UsageWindowItem(id: id, label: label, window: window, retainedAge: retained ? store.age(of: window) : nil, accountStale: store.isAccountStale(account))
        }
    }

    @ViewBuilder
    private var status: some View {
        let age = store.age(account).map(UsageFormat.age)
        if let failure = row.failure {
            let reason = failure.displayMessage + (outage.map { " · \($0)" } ?? "")
            let text = row.snapshot == nil
                ? reason
                : "Couldn’t refresh · \(reason)" + (age.map { " · \($0) ago" } ?? "")
            UsageStatusLine(text: text, symbol: "exclamationmark.triangle.fill", isError: true) {
                CooldownAware {
                    PanelActionButton(title: "Retry") { store.refresh(account: account) }
                        .disabled(!store.canRefresh(account))
                        .help(store.canRefresh(account) ? "Refresh \(name) again" : "Wait a moment before retrying")
                        .accessibilityLabel("Retry \(name)")
                }
            }
        } else if row.previousAccount {
            UsageStatusLine(text: "Previous account — stale" + (age.map { " · updated \($0) ago" } ?? ""), isError: false)
        } else if row.snapshot == nil {
            UsageStatusLine(text: "Reading usage…", symbol: "hourglass", isError: false) { EmptyView() }
        } else if row.isCached, let snapshot = row.snapshot {
            UsageStatusLine(text: UsageFormat.cachedStatus(snapshot.receivedAt, now: now, refreshing: row.isRefreshing), isError: false)
        } else if store.isAccountStale(account), let age {
            UsageStatusLine(text: "Updated \(age) ago", isError: false)
        }
    }

    private var metadata: String {
        guard let snapshot = row.snapshot else { return "Codex app-server · No successful refresh · Account: \(account.rawValue)" }
        let time = snapshot.receivedAt.formatted(date: .omitted, time: .shortened)
        let version = snapshot.codexVersion.map { " · v\($0)" } ?? ""
        // No ticking age, so the tooltip stays put between refreshes.
        return "\(snapshot.source)\(version) · \(time) · Account: \(account.rawValue)"
    }
}

/// The ticket's details, observing the store so the action and status stay current while open.
struct CodexResetDetails: View {
    @ObservedObject var store: CodexUsageStore
    let account: CodexAccountID
    let name: String
    let now: Date
    var maxHeight: CGFloat = 310
    var atRiskLimits: [String] = []
    var onUse: () -> Void = {}

    var body: some View {
        BankedResetDetails(name: name, summary: store.row(for: account).snapshot?.bankedResets,
                           stale: store.isAccountStale(account), age: store.age(account), now: now,
                           atRiskLimits: atRiskLimits, reset: store.resetAvailability(account),
                           status: store.resetStatus[account], maxHeight: maxHeight, onUse: onUse)
    }
}

/// The reliable confirmation path even when notification actions aren't available.
private struct CLIResetPromptLine: View {
    @ObservedObject var controller: CLIResetController
    let account: CodexAccountID

    var body: some View {
        if let prompt = controller.prompts[account] {
            VStack(alignment: .leading, spacing: 6) {
                Text(prompt.text).font(.callout)
                HStack {
                    PanelActionButton(title: "Reset") { controller.respond(account, accepted: true) }
                        .accessibilityLabel("Use a banked reset on \(prompt.name)")
                    PanelActionButton(title: "Not now") { controller.respond(account, accepted: false) }
                }
            }
        }
    }
}
