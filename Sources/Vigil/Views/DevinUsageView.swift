import SwiftUI

struct DevinAccountBlock: View {
    @ObservedObject var store: DevinUsageStore
    let name: String
    let now: Date
    var detailSelection: Binding<QuotaDetailSelection?> = .constant(nil)
    var detailMaxHeight: CGFloat = 420

    private var item: UsageWindowItem? {
        store.liveWindow(at: now).map {
            UsageWindowItem(id: "weekly", label: "Weekly", window: $0, retainedAge: nil, accountStale: store.isAccountStale(at: now))
        }
    }
    private func evidence(_ item: UsageWindowItem) -> QuotaPace.Evidence {
        store.history?.evidence(for: DevinUsageStore.historyKey, window: item.window) ?? .init()
    }
    var entries: [QuotaPaceDetailItem] {
        item.map { [QuotaPaceDetailItem(provider: "devin", slot: "devin", item: $0, now: now, evidence: evidence($0), forecaster: store.history?.forecaster)] } ?? []
    }
    var body: some View {
        let age = store.age(at: now)
        VStack(alignment: .leading, spacing: 9) {
            UsageAccountHeader(name: name, isRefreshing: store.row.isRefreshing, provider: .devin)
                .help(DevinStatus.headerHelp(age: age))
            if let item {
                UsageWindowRow(account: name, item: item, now: now, provider: "devin", slot: "devin",
                               detailSelection: detailSelection, evidence: evidence(item), dimmed: store.isAccountStale(at: now))
            }
            if let failure = store.row.failure {
                UsageStatusLine(text: failure.displayMessage, isError: true)
            }
            if let reading = store.row.reading {
                if store.isSpent(at: now) {
                    UsageStatusLine(text: DevinStatus.spentText(reading, age: age), isError: false)
                } else {
                    if !reading.weeklyReported {
                        Text(DevinUsageError.weeklyNotReported.displayMessage).font(.callout).foregroundStyle(.secondary)
                    }
                    if let age { Text(DevinStatus.caption(age: age)).font(.caption).foregroundStyle(.secondary) }
                }
            } else if store.row.failure == nil {
                Text(store.row.noReading ? DevinStatus.noReadingMessage : "Reading usage…").font(.caption).foregroundStyle(.secondary)
            }
        }
        .background(alignment: .bottom) {
            Color.clear.frame(height: 1)
                .detailPopup(isPresented: QuotaDetailSelection.quotaPresented(provider: "devin", slot: "devin", selection: detailSelection), selection: detailSelection) {
                    QuotaAccountDetails(name: name, provider: .devin, entries: entries, selection: detailSelection, now: now, maxHeight: detailMaxHeight)
                }
        }
        .onChange(of: entries.map(\.key), initial: true) { _, keys in
            let kept = QuotaDetailSelection.retained(detailSelection.wrappedValue, provider: "devin", slot: "devin", available: keys)
            if kept != detailSelection.wrappedValue { detailSelection.wrappedValue = kept }
        }
        .onDisappear {
            if detailSelection.wrappedValue?.quotaKey(provider: "devin", slot: "devin") != nil { detailSelection.wrappedValue = nil }
        }
    }
}

/// The Devin status line, worded like Antigravity; Setup passes `detected` to show
/// "Found"/"Not found" while the account is off.
@MainActor
enum DevinStatus {
    static let footnote = "Vigil reads the usage Devin last saved on this Mac. Devin saves it now and then, often when a session starts, so the value can be hours old."
    static let noReadingMessage = "No Devin usage yet"

    static func resolve(
        enabled: Bool, detected: Bool?, folderExists: Bool?, failure: DevinUsageError?, noReading: Bool,
        reading: DevinUsageReading?, spent: Bool, isRefreshing: Bool, age: TimeInterval?
    ) -> (text: String, warning: Bool)? {
        guard enabled else { return detected.map { ($0 ? "Found" : "Not found", false) } }
        if let failure { return (failure.displayMessage, true) }
        if let reading {
            if spent { return (spentText(reading, age: age), false) }
            if !reading.weeklyReported { return (DevinUsageError.weeklyNotReported.displayMessage + updated(age), false) }
            return ("OK" + updated(age), false)
        }
        if folderExists == false { return ("Not set up", false) }
        if noReading { return (noReadingMessage, false) }
        return isRefreshing ? ("Reading usage…", false) : nil
    }

    static func resolve(_ store: DevinUsageStore, enabled: Bool, detected: Bool?, now: Date? = nil) -> (text: String, warning: Bool)? {
        resolve(enabled: enabled, detected: detected, folderExists: store.setup.folderExists, failure: store.row.failure,
                noReading: store.row.noReading, reading: store.row.reading, spent: store.isSpent(at: now),
                isRefreshing: store.row.isRefreshing, age: store.age(at: now))
    }

    static func spentText(_ reading: DevinUsageReading, age: TimeInterval?) -> String {
        (reading.weekly?.resetsAt == nil ? DevinUsageStore.expiredMessage : DevinUsageStore.spentMessage) + updated(age)
    }

    static func caption(age: TimeInterval) -> String { "Updated \(UsageFormat.age(age)) ago · from Devin’s own cache" }

    static func headerHelp(age: TimeInterval?) -> String { "Devin CLI cache" + (age.map { "; updated \(UsageFormat.age($0)) ago" } ?? "") }

    private static func updated(_ age: TimeInterval?) -> String { age.map { " · updated \(UsageFormat.age($0)) ago" } ?? "" }
}

struct DevinAccountSection: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var store: DevinUsageStore
    var place: AccountLayout.Place = .settings
    /// Setup only: whether the Devin CLI cache folder exists, shown while off.
    var detected: Bool? = nil
    var footer: String? = nil

    var body: some View {
        Section {
            AccountRows(account: .devin, enabled: $settings.devinEnabled, place: place,
                        status: DevinStatus.resolve(store, enabled: settings.devinEnabled, detected: detected)) { rows in
                if rows.contains(.name) { AccountNameRows(settings: settings, account: .devin) }
                if rows.contains(.note) { Text(DevinStatus.footnote).font(.caption).foregroundStyle(.secondary) }
                if rows.contains(.clearHistory) {
                    Button("Clear Devin history…") {
                        DeleteHistoryConfirmation.present(message: "Clear Devin history?", informative: "Removes only Devin’s saved usage and forecasts from this Mac.") { store.clearHistory() }
                    }
                }
            }
        } header: {
            Text(AccountRef.devin.headingTitle)
        } footer: {
            if let footer { Text(footer).settingsFooter() }
        }
    }
}
