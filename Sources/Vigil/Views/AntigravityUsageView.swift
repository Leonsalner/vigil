import VigilCLICore
import SwiftUI

struct AntigravityAccountBlock: View {
    @ObservedObject var store: AntigravityUsageStore
    let name: String
    let now: Date
    var detailSelection: Binding<QuotaDetailSelection?> = .constant(nil)
    var detailMaxHeight: CGFloat = 420

    private var items: [UsageWindowItem] {
        store.visibleBuckets.compactMap { bucket in
            bucket.window.map { window in
                UsageWindowItem(id: bucket.id, label: bucket.label, window: window,
                                retainedAge: window.observedAt < (store.row.snapshot?.receivedAt ?? .distantPast) ? store.age(of: window) : nil,
                                accountStale: store.isAccountStale, modelID: bucket.id)
            }
        }
    }
    var entries: [QuotaPaceDetailItem] {
        items.map { item in
            let key = QuotaKey(provider: "antigravity", slot: "antigravity", durationMinutes: item.window.durationMinutes, modelID: item.modelID)
            return QuotaPaceDetailItem(provider: "antigravity", slot: "antigravity", item: item, now: now,
                                       evidence: store.history?.evidence(for: key, window: item.window) ?? .init(),
                                       scope: item.label, forecaster: store.history?.forecaster)
        }
    }
    static func failureText(_ failure: AntigravityUsageError, hasSnapshot: Bool, age: TimeInterval?) -> String {
        guard hasSnapshot else { return failure.displayMessage }
        return "Couldn’t refresh · \(failure.displayMessage)" + (age.map { " · \(UsageFormat.age($0)) ago" } ?? "")
    }

    static func staleCaption(hasSnapshot: Bool, isCached: Bool, isAccountStale: Bool, age: TimeInterval?) -> String? {
        guard hasSnapshot, !isCached, isAccountStale, let age else { return nil }
        return "Updated \(UsageFormat.age(age)) ago"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            UsageAccountHeader(name: name, isRefreshing: store.row.isRefreshing, provider: .antigravity)
                .help("agy /usage" + (store.age.map { "; updated \(UsageFormat.age($0)) ago" } ?? ""))
            ForEach(items) { item in
                let key = QuotaKey(provider: "antigravity", slot: "antigravity", durationMinutes: item.window.durationMinutes, modelID: item.modelID)
                UsageWindowRow(account: name, item: item, now: now, provider: "antigravity", slot: "antigravity",
                               detailSelection: detailSelection, evidence: store.history?.evidence(for: key, window: item.window) ?? .init(),
                               dimmed: store.row.failure != nil || store.row.isCached || store.isPausedAfterActivity)
            }
            ForEach(store.visibleBuckets.filter { $0.window == nil }) { bucket in
                Text("\(bucket.label): \(bucket.unavailableReason ?? "Unavailable")" + (bucket.usedPercent.map { " · \(MenuBarText.percent($0)) used" } ?? "")).font(.caption).foregroundStyle(.secondary)
            }
            if store.row.snapshot?.buckets.isEmpty == true { Text("No usage limits reported").font(.callout).foregroundStyle(.secondary) }
            else if store.row.snapshot != nil, store.visibleBuckets.isEmpty { Text("All Antigravity limits are hidden.").font(.callout).foregroundStyle(.secondary) }
            if let failure = store.row.failure {
                UsageStatusLine(text: Self.failureText(failure, hasSnapshot: store.row.snapshot != nil, age: store.age),
                                symbol: "exclamationmark.triangle", isError: true) {
                    CooldownAware {
                        PanelActionButton(title: "Retry Antigravity") { store.refresh() }.disabled(!store.canRefresh)
                    }
                }
            } else if store.row.isCached, let snapshot = store.row.snapshot {
                Text(UsageFormat.cachedStatus(snapshot.receivedAt, now: now, refreshing: store.row.isRefreshing)).font(.caption).foregroundStyle(.secondary)
            } else if let stale = Self.staleCaption(hasSnapshot: store.row.snapshot != nil, isCached: store.row.isCached, isAccountStale: store.isAccountStale, age: store.age) {
                UsageStatusLine(text: stale, isError: false)
            } else if store.row.snapshot == nil {
                Text("Reading usage…").font(.caption).foregroundStyle(.secondary)
            }
        }
        .background(alignment: .bottom) {
            Color.clear.frame(height: 1)
                .detailPopup(isPresented: QuotaDetailSelection.quotaPresented(provider: "antigravity", slot: "antigravity", selection: detailSelection), selection: detailSelection) {
                    QuotaAccountDetails(name: name, provider: .antigravity, entries: entries, selection: detailSelection, now: now, maxHeight: detailMaxHeight)
                }
        }
        .onChange(of: entries.map(\.key), initial: true) { _, keys in
            let kept = QuotaDetailSelection.retained(detailSelection.wrappedValue, provider: "antigravity", slot: "antigravity", available: keys)
            if kept != detailSelection.wrappedValue { detailSelection.wrappedValue = kept }
        }
        .onDisappear {
            if detailSelection.wrappedValue?.quotaKey(provider: "antigravity", slot: "antigravity") != nil { detailSelection.wrappedValue = nil }
        }
    }
}

/// The Antigravity status line, worded like Codex and Claude; Setup passes `detected` to show
/// "Found"/"Not found" while the account is off.
enum AntigravityStatus {
    static func resolve(
        enabled: Bool, detected: Bool?, executableExists: Bool?, failure: AntigravityUsageError?,
        hasSnapshot: Bool, isRefreshing: Bool, age: TimeInterval?
    ) -> (text: String, warning: Bool)? {
        guard enabled else { return detected.map { ($0 ? "Found" : "Not found", false) } }
        if let failure { return (failure.displayMessage, true) }
        if hasSnapshot { return ("OK" + (age.map { " · updated \(UsageFormat.age($0)) ago" } ?? ""), false) }
        if executableExists == false { return ("Not set up", false) }
        return isRefreshing ? ("Reading usage…", false) : nil
    }
}

struct AntigravityAccountSection: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var store: AntigravityUsageStore
    var place: AccountLayout.Place = .settings
    /// Setup only: whether agy was found, shown while off.
    var detected: Bool? = nil
    var footer: String? = nil
    private func groupBinding(_ group: AntigravityLimitGroup) -> Binding<Bool> {
        switch group {
        case .gemini: $settings.antigravityShowGeminiBuckets
        case .argon: $settings.antigravityShowArgonBuckets
        case .shared: $settings.antigravityShowSharedBuckets
        case .other: $settings.antigravityShowOtherBuckets
        }
    }
    var body: some View {
        Section {
            AccountRows(account: .antigravity, enabled: $settings.antigravityEnabled, place: place,
                        status: AntigravityStatus.resolve(
                            enabled: settings.antigravityEnabled, detected: detected, executableExists: store.setup.executableExists,
                            failure: store.row.failure, hasSnapshot: store.row.snapshot != nil, isRefreshing: store.row.isRefreshing, age: store.age)) { rows in
                if rows.contains(.name) { AccountNameRows(settings: settings, account: .antigravity) }
                if rows.contains(.groups) {
                    ForEach(AntigravityGroupSwitch.options(buckets: store.row.snapshot?.buckets ?? [], visibility: store.visibility, hasReadSinceLaunch: store.hasReadSinceLaunch), id: \.group) { option in
                        Toggle(isOn: groupBinding(option.group)) {
                            HStack {
                                Text(option.group.title)
                                if let status = option.status { Text(status).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                if rows.contains(.note) {
                    Text("Hidden limits still contribute to usage history and forecasts. Login changes cannot be detected; clear this history after switching Google accounts.").font(.caption).foregroundStyle(.secondary)
                }
                if rows.contains(.clearHistory) {
                    Button("Clear Antigravity history…") {
                        DeleteHistoryConfirmation.present(message: "Clear Antigravity history?", informative: "Removes only Antigravity’s saved usage and forecasts from this Mac.") { store.clearHistory() }
                    }
                }
            }
        } header: {
            Text(AccountRef.antigravity.headingTitle)
        } footer: {
            if let footer { Text(footer).settingsFooter() }
        }
    }
}
