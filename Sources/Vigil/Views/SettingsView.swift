import AppKit
import Combine
import SwiftUI
import os

/// Settings presentation steps, kept by `log show --info --predicate 'subsystem == "com.leon.vigil"'`.
private let settingsLog = Logger(subsystem: "com.leon.vigil", category: "settings")

/// The Settings tabs, in toolbar order. Each pane has a fixed content size and scrolls.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general = "General", menuBar = "Menu Bar", keepAwake = "Keep Awake", accounts = "Accounts"
    case notifications = "Notifications"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .menuBar: "menubar.rectangle"
        case .keepAwake: "sun.max"
        case .accounts: "person.2"
        case .notifications: "bell.badge"
        }
    }
    var size: CGSize {
        switch self {
        case .general: CGSize(width: 540, height: 520)
        case .menuBar: CGSize(width: 540, height: 680)
        case .keepAwake: CGSize(width: 540, height: 640)
        case .accounts: CGSize(width: 540, height: 640)
        case .notifications: CGSize(width: 540, height: 640)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var shortcut: PanelShortcutController
    let notificationAccess: NotificationAccess
    let recordShortcut: () -> Void
    let pane: SettingsPane
    /// Settings › General › Run Setup… (SU1).
    var runSetup: () -> Void = {}
    @State private var showsLowBatteryOptions = false
    @Environment(SettingsSearch.self) private var search: SettingsSearch?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            if let search, search.isExpanded {
                SettingsSearchBar(search: search)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            content
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: search?.isExpanded)
        .sheet(isPresented: $showsLowBatteryOptions) { LowBatteryOptions(settings: settings) }
    }

    private var content: some View {
        ScrollViewReader { proxy in
            Group {
                if let search, search.isSearching {
                    SettingsSearchResults(search: search)
                } else {
                    Form {
                        switch pane {
                        case .general: general
                        case .menuBar: menuBar
                        case .keepAwake: keepAwake
                        case .accounts: accounts
                        case .notifications: NotificationSettings(settings: settings, access: notificationAccess)
                        }
                    }
                    .formStyle(.grouped)
                    .task(id: search?.pendingJump?.token) {
                        guard let search, let pending = search.pendingJump, pending.entry.pane == pane else { return }
                        do { try await Task.sleep(for: search.jumpDelay) } catch { return }
                        guard let jump = search.takePendingJump(for: pane, token: pending.token),
                              let anchor = jump.entry.anchor else { return }
                        withAnimation(reduceMotion ? nil : .smooth) { proxy.scrollTo(anchor, anchor: .center) }
                    }
                }
            }
        }
    }

    private func picker<T: Hashable>(_ title: String, _ values: [T], _ selection: Binding<T>,
                                     label: @escaping (T) -> String) -> some View {
        Picker(title, selection: selection) {
            ForEach(values, id: \.self) { Text(label($0)).tag($0) }
        }
    }

    @ViewBuilder private var general: some View {
        Section {
            LabeledContent("Show or hide panel") {
                HStack(spacing: 4) {
                    Button(shortcut.isRecording ? "Type shortcut…" : settings.panelShortcut?.display ?? "Record Shortcut") {
                        if shortcut.isRecording { shortcut.cancelRecording() } else { recordShortcut() }
                    }
                    .accessibilityLabel("Keyboard shortcut")
                    .accessibilityValue(shortcut.isRecording ? "Type shortcut" : settings.panelShortcut?.spokenName ?? "None")
                    Button { shortcut.select(nil) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .disabled(settings.panelShortcut == nil)
                        .accessibilityLabel("Clear keyboard shortcut")
                }
            }
            .settingsAnchor("panelShortcut")
            if let hint = shortcut.recordingHint {
                Label(hint, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if case .unavailable(let message) = settings.shortcutStatus {
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        } header: {
            Text("Keyboard Shortcut")
        } footer: {
            Text("Works from any app. Include ⌃ or ⌥. Esc cancels, Delete clears.").settingsFooter()
        }
        Section {
            picker("Check agents every", ThreadStore.availableIntervals, $settings.pollInterval, label: MenuLabels.seconds)
                .settingsAnchor("pollInterval")
            picker("Refresh usage every", SettingsStore.availableUsageCadences, $settings.usageCadence, label: MenuLabels.minutes)
                .settingsAnchor("usageCadence")
        } header: {
            Text("Checking")
        } footer: {
            Text("Opening the panel also refreshes usage.").settingsFooter()
        }
        Section {
            Toggle("Keep usage history", isOn: $settings.keepUsageHistory)
                .settingsAnchor("keepUsageHistory")
            LabeledContent("Saved history") {
                Button("Delete History…") { DeleteHistoryConfirmation.present { settings.deleteUsageHistory() } }
            }
            .settingsAnchor("deleteHistory")
        } header: {
            Text("Usage History")
        } footer: {
            Text("Saves the limits Vigil already reads, on this Mac only: 14 days of readings and 26 weeks of summaries. Turning it off stops saving and keeps what’s there.").settingsFooter()
        }
        Section {
            CommandLineToolSettings()
                .settingsAnchor("commandLineTool")
        } header: {
            Text("Command-line tool")
        } footer: {
            Text("Agents run vigil limits, vigil refresh and vigil status. vigil --help lists everything.").settingsFooter()
        }
        Section {
            LaunchAtLoginRow()
                .settingsAnchor("launchAtLogin")
            CrashRelaunchRow()
                .settingsAnchor("crashRelaunch")
        }
        Section {
            LabeledContent("Setup Assistant") {
                Button("Run Setup…") { runSetup() }
            }
            .settingsAnchor("runSetup")
        } footer: {
            Text("Walks through accounts, the command-line tool, closed lid and notifications again.").settingsFooter()
        }
    }

    @ViewBuilder private var keepAwake: some View {
        Section {
            picker("Stay awake after agents stop", ThreadStore.availableAfterAgentsStop, $settings.afterAgentsStop, label: MenuLabels.minutes)
                .settingsAnchor("afterAgentsStop")
            picker("If tracking is lost, stay awake", ThreadStore.availableUnknownRetry, $settings.unknownRetry, label: MenuLabels.minutes)
                .settingsAnchor("unknownRetry")
        } header: {
            Text("After Agents Stop")
        } footer: {
            Text("Tracking is lost when Vigil can’t read T3 or doesn’t recognise an agent. Low battery mode can shorten both.").settingsFooter()
        }
        HoldPresetsSection(settings: settings)
        Section {
            Toggle("Put the Mac to sleep when agents finish", isOn: $settings.sleepWhenAgentsFinish)
                .settingsAnchor("sleepWhenAgentsFinish")
            Toggle("Put the Mac to sleep when a timed hold ends", isOn: $settings.sleepWhenHoldEnds)
                .settingsAnchor("sleepWhenHoldEnds")
            Toggle("Sleep when Vigil lets go with the lid closed", isOn: $settings.sleepOnLidClosedRelease)
                .disabled(!settings.closedLidProtection)
                .settingsAnchor("sleepOnLidClosedRelease")
            Toggle("Let agents put the Mac to sleep", isOn: $settings.agentSleep)
                .settingsAnchor("agentSleep")
        } header: {
            Text("Sleep")
        } footer: {
            Text("When agents finish, or a timed hold ends, and you’re away, Vigil waits until the screen is off and no agent needs you or audio plays. vigil hold … --sleep or --no-sleep overrides the hold setting for one hold. Agents can also run vigil sleep: a 15 s countdown, cancelled by keyboard or mouse input.").settingsFooter()
        }
        Section {
            picker("Let the Mac sleep below", ThreadStore.availableBatteryThresholds, $settings.batteryThreshold, label: MenuLabels.percent)
                .settingsAnchor("batteryThreshold")
            Toggle("Also pause keep-awake I started", isOn: $settings.manualHoldsHonorCutoff)
                .settingsAnchor("manualHoldsHonorCutoff")
            LabeledContent("Low battery mode") {
                HStack {
                    Picker("Low battery mode", selection: $settings.lowBatteryMode) {
                        ForEach(LowBatteryMode.all, id: \.self) { Text(MenuLabels.lowBatteryMode($0)).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                    Button("Options…") { showsLowBatteryOptions = true }
                        .disabled(settings.lowBatteryMode == .off)
                }
            }
            .settingsAnchor("lowBatteryMode")
        } header: {
            Text("On Battery")
        } footer: {
            Text("On battery only. Keep-awake picks up again when you plug in. Low battery mode checks less often and stays awake for less time.").settingsFooter()
        }
        ClosedLidSettings(settings: settings, controller: settings.closedLid)
    }

    static let badgeFooter = "Badges identify each account beside its logo."

    @ViewBuilder private var menuBar: some View {
        Section {
            MenuBarSettingsPreview(settings: settings, threads: settings.threadStore,
                                   codex: settings.codexStore, claude: settings.claudeStore, claude2: settings.claude2Store, antigravity: settings.antigravityStore,
                                   devin: settings.devinStore)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .trailing) {
                    MenuBarReadingHelpButton(settings: settings, threads: settings.threadStore, codex: settings.codexStore,
                                             claude: settings.claudeStore, claude2: settings.claude2Store, antigravity: settings.antigravityStore,
                                             devin: settings.devinStore)
                }
        }
        Section {
            picker("Menu bar shows", MenuBarMode.allCases, $settings.menuBarMode, label: \.label)
                .settingsAnchor("menuBarMode")
            picker("Count agents that need you", MenuBarWaitingCount.allCases, $settings.menuBarWaitingCount, label: \.label)
                .disabled(settings.menuBarMode == .usage)
                .settingsAnchor("menuBarWaitingCount")
        } footer: {
            Text("Both shows agent status while agents work, or when Vigil can’t tell.").settingsFooter()
        }
        Section {
            picker("Show usage", MenuBarShowUsage.allCases, $settings.menuBarShowUsage, label: \.label)
                .settingsAnchor("menuBarShowUsage")
            Toggle("Hide full limits", isOn: $settings.menuBarHideFullLimits)
                .help("Limits at 100% leave the menu bar until they reset.")
                .settingsAnchor("menuBarHideFullLimits")
            MenuBarLimitList(settings: settings, claude: settings.claudeStore, claude2: settings.claude2Store, antigravity: settings.antigravityStore)
            picker("Also show others", MenuBarHighestAlso.allCases, $settings.menuBarHighestAlso, label: \.label)
                .disabled(!settings.menuBarLimits.keys.contains { $0.kind == .highest })
                .settingsAnchor("menuBarHighestAlso")
        } header: {
            Text("Usage Limits")
        } footer: {
            Text(MenuBarLimitList.ruleFooter).settingsFooter()
        }
        MenuBarMarkersSection(settings: settings, antigravity: settings.antigravityStore)
        Section {
            picker("Limit names", MenuBarWindowNames.allCases, $settings.menuBarWindowNames, label: \.label)
                .settingsAnchor("windowNames")
            picker("Account labels", MenuBarLabelStyle.allCases, $settings.menuBarLabels, label: \.label)
                .settingsAnchor("accountLabels")
            picker("Badge position", MenuBarCodexMarker.allCases, $settings.menuBarCodexMarker, label: \.label)
                .disabled(settings.menuBarLabels == .plainText)
                .settingsAnchor("badgePosition")
            ForEach(AccountRef.allCases, id: \.self) { account in
                LabeledContent("\(account.title) badge") {
                    AccountBadgePicker(settings: settings, account: account, accessibility: "\(account.title) badge")
                }
            }
        } header: {
            Text("Accounts in the Menu Bar")
        } footer: {
            Text(Self.badgeFooter).settingsFooter()
        }
    }

    @ViewBuilder private var accounts: some View {
        AccountsTab(settings: settings)
    }
}

struct MenuBarMarkersSection: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var antigravity: AntigravityUsageStore

    static func canUseMarker(
        _ kind: MenuBarWindowKind,
        limits: Set<MenuBarLimit>,
        antigravityBuckets: [AntigravityBucket]
    ) -> Bool {
        limits.contains { limit in
            switch limit.kind {
            case .highest:
                return true
            case .window(.fiveHour):
                return kind == .fiveHour
            case .window(.weekly), .window(.model):
                return kind == .weekly
            case .window(.bucket(let id)):
                guard let bucket = antigravityBuckets.first(where: { $0.id == id }) else { return false }
                return bucket.durationMinutes == (kind == .fiveHour ? 300 : 10_080)
            }
        }
    }

    var body: some View {
        let limits = Set(settings.menuBarLimits.keys)
        let buckets = antigravity.row.snapshot?.buckets ?? []
        Section {
            Picker("Show markers on", selection: $settings.menuBarMarkerScope) {
                ForEach(MenuBarMarkerScope.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .settingsAnchor("markerScope")
            Toggle("Show 5-hour marker", isOn: $settings.menuBarFiveHourMarker)
                .disabled(!Self.canUseMarker(.fiveHour, limits: limits, antigravityBuckets: buckets))
                .settingsAnchor("fiveHourMarker")
            Toggle("Show weekly marker", isOn: $settings.menuBarWeeklyMarker)
                .disabled(!Self.canUseMarker(.weekly, limits: limits, antigravityBuckets: buckets))
                .settingsAnchor("weeklyMarker")
            if settings.menuBarFiveHourMarker || settings.menuBarWeeklyMarker {
                Picker("Marker position", selection: $settings.menuBarMarkerPosition) {
                    ForEach(MenuBarMarkerPosition.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
        } header: {
            Text("Markers")
        }
    }
}

/// One native section per provider; each account in it is an Add button while off, or its switch
/// and details while on.
struct AccountsTab: View {
    @ObservedObject var settings: SettingsStore

    var body: some View {
        Section(MenuBarProvider.codex.displayName) {
            PrimaryCodexAccount(settings: settings, store: settings.codexStore)
                .settingsAnchor("codexAccounts")
            SecondCodexAccountSection(settings: settings, store: settings.codexStore)
            Toggle("Let the command line use banked resets without asking", isOn: $settings.cliResetWithoutAsking)
                .help("Allows vigil reset --force to spend a banked reset without a prompt.")
                .settingsAnchor("cliResetWithoutAsking")
        }
        Section(MenuBarProvider.claude.displayName) {
            PrimaryClaudeAccount(settings: settings, store: settings.claudeStore)
                .settingsAnchor("claudeAccounts")
            SecondClaudeAccountSection(settings: settings, store: settings.claude2Store, first: settings.claudeStore)
        }
        AntigravityAccountSection(settings: settings, store: settings.antigravityStore)
            .settingsAnchor("antigravityAccount")
        DevinAccountSection(settings: settings, store: settings.devinStore)
            .settingsAnchor("devinAccount")
    }
}

/// Which rows an account shows. Settings shows one Add button while an account is off; the setup
/// assistant keeps only the switch (its Codex and Claude rows are laid out in `SetupAccounts`).
enum AccountLayout {
    enum Place { case settings, setup }
    enum Row: Equatable { case add, toggle, folder, name, groups, note, clearHistory }
    enum AddResult: Equatable { case turnedOn, revealedFolder }

    /// `revealed`: Add was pressed on a second account without a folder, which shows the switch
    /// and folder field so the folder can be chosen first.
    static func rows(_ account: AccountRef, in place: Place, enabled: Bool, revealed: Bool = false) -> [Row] {
        guard place == .settings else { return [.toggle] }
        let shown = enabled || revealed
        var rows: [Row] = [shown ? .toggle : .add]
        if enabled { rows.append(.name) }
        if shown, account == .codex2 || account == .claude2 { rows.append(.folder) }
        if enabled {
            if account == .antigravity { rows += [.groups, .note] }
            if account == .devin { rows.append(.note) }
            if account == .antigravity || account == .devin { rows.append(.clearHistory) }
        }
        return rows
    }

    static func addTitle(_ account: AccountRef) -> String {
        switch account {
        case .codex: "Add Codex account"
        case .codex2: "Add second Codex account"
        case .claude: "Add Claude account"
        case .claude2: "Add second Claude account"
        case .antigravity: "Add Antigravity account"
        case .devin: "Add Devin account"
        }
    }

    /// Turns the account on, or only reveals the folder field when a second account has no folder yet.
    static func add(needsFolder: Bool, enabled: Binding<Bool>) -> AddResult {
        if needsFolder { return .revealedFolder }
        enabled.wrappedValue = true
        return .turnedOn
    }
}

/// One account's rows inside its provider section: the Add button, or the switch with its status
/// line followed by the details for `AccountLayout.rows`.
struct AccountRows<Details: View>: View {
    let account: AccountRef
    @Binding var enabled: Bool
    var place: AccountLayout.Place = .settings
    /// When set, the Add button and the switch are greyed out with this reason as their help.
    var lock: String? = nil
    /// A second account without a folder: Add reveals the folder field and the switch waits for a folder.
    var needsFolder = false
    var status: (text: String, warning: Bool)? = nil
    @ViewBuilder let details: ([AccountLayout.Row]) -> Details
    @State private var revealed = false

    var body: some View {
        let rows = AccountLayout.rows(account, in: place, enabled: enabled, revealed: revealed)
        let switchLock = lock ?? (needsFolder && !enabled ? SecondAccountFolder.chooseFirst : nil)
        Group {
            if rows.contains(.add) {
                Button(AccountLayout.addTitle(account)) {
                    revealed = AccountLayout.add(needsFolder: needsFolder, enabled: $enabled) == .revealedFolder
                }
                .disabled(lock != nil)
                .help(lock ?? "")
            } else {
                Toggle(isOn: $enabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.headingTitle)
                        AccountStatusRow(status: status, enabled: enabled)
                    }
                }
                    .accessibilityLabel("\(account.headingTitle) enabled, \(AccountStatusRow.text(status: status, enabled: enabled))")
                    .disabled(switchLock != nil)
                    .help(switchLock ?? "")
            }
            details(rows)
        }
        .onChange(of: enabled) { revealed = false }
    }
}

/// Account status, also used as the subtitle of its Settings toggle.
struct AccountStatusRow: View {
    let status: (text: String, warning: Bool)?
    let enabled: Bool

    var body: some View {
        Group {
            if let status, let symbol = Self.symbol(for: status) {
                Label(status.text, systemImage: symbol)
                    .foregroundStyle(status.warning ? Color.orange : Color.secondary)
            } else {
                Text(Self.text(status: status, enabled: enabled)).foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    static func text(status: (text: String, warning: Bool)?, enabled: Bool) -> String {
        status?.text ?? (enabled ? "Not read yet" : "Off")
    }

    /// A warning triangle for a problem, a check only for a good reading; "Not set up" and
    /// "Reading usage…" get no icon.
    static func symbol(for status: (text: String, warning: Bool)) -> String? {
        if status.warning { return "exclamationmark.triangle.fill" }
        return status.text.hasPrefix("OK") ? "checkmark.circle" : nil
    }
}

/// The account name saves as typed.
struct AccountNameRows: View {
    @ObservedObject var settings: SettingsStore
    let account: AccountRef

    var body: some View {
        NicknameField(settings: settings, account: account, title: "Name", accessibility: "\(account.title) name")
    }
}

/// The status of a first account, whose folder is fixed.
@MainActor
enum PrimaryAccountStatus {
    static func codex(_ store: CodexUsageStore) -> (text: String, warning: Bool)? {
        guard store.isEnabled(.codex) else { return nil }
        guard store.availability(.codex).isVisible else { return ("Not set up", false) }
        let row = store.row(for: .codex)
        if row.failure == .loginRequired { return ("Login required — run codex login", true) }
        return Codex2Status.resolve(problem: nil, folderExists: true, row: row, folderText: "~/.codex", age: store.age(.codex))
    }

    static func claude(_ store: ClaudeUsageStore) -> (text: String, warning: Bool)? {
        guard store.isEnabled else { return nil }
        guard store.availability.isVisible else { return ("Not set up", false) }
        if store.row.failure == .loginRequired, !store.isPausedAfterActivity { return ("Login required — run claude and /login", true) }
        return Claude2Status.resolve(problem: nil, folderExists: true, row: store.row, isPaused: store.isPausedAfterActivity,
                                     sameLogin: false, folderText: "~/.claude", age: store.age)
    }
}

/// Settings › Accounts › Codex 1: status and name.
struct PrimaryCodexAccount: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var store: CodexUsageStore

    var body: some View {
        let status = PrimaryAccountStatus.codex(store)
        AccountRows(account: .codex, enabled: $settings.codexEnabled, lock: store.accountSwitchLock(.codex), status: status) { rows in
            if rows.contains(.name) { AccountNameRows(settings: settings, account: .codex) }
        }
    }
}

/// Settings › Accounts › Claude: status and name.
struct PrimaryClaudeAccount: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var store: ClaudeUsageStore

    var body: some View {
        let status = PrimaryAccountStatus.claude(store)
        AccountRows(account: .claude, enabled: $settings.claudeEnabled, status: status) { rows in
            if rows.contains(.name) { AccountNameRows(settings: settings, account: .claude) }
        }
    }
}

/// Settings › Accounts › Codex 2 (CA3): the CODEX_HOME folder, its status and name.
/// The folder commits on blur, Return or disappearance; Vigil never creates it.
struct SecondCodexAccountSection: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var store: CodexUsageStore
    @State private var problem: AccountFolder.Problem?

    private var status: (text: String, warning: Bool)? {
        Self.status(
            enabled: settings.codex2Enabled, problem: problem,
            folderExists: settings.codex2FolderURL.map(UsageSetupCheck.directoryExists) ?? false,
            row: store.row(for: .codex2), folderText: settings.codex2Folder, age: store.age(.codex2)
        )
    }

    static func status(
        enabled: Bool, problem: AccountFolder.Problem?, folderExists: Bool,
        row: CodexUsageRow, folderText: String?, age: TimeInterval?
    ) -> (text: String, warning: Bool)? {
        if let problem { return (problem.message, true) }
        guard enabled else { return nil }
        return Codex2Status.resolve(
            problem: nil, folderExists: folderExists, row: row, folderText: folderText, age: age
        )
    }

    var body: some View {
        let status = status
        AccountRows(account: .codex2, enabled: $settings.codex2Enabled, lock: store.accountSwitchLock(.codex2),
                    needsFolder: settings.codex2Folder == nil, status: status) { rows in
            if rows.contains(.name) { AccountNameRows(settings: settings, account: .codex2) }
            if rows.contains(.folder) { SecondAccountFolderField(settings: settings, account: .codex2, problem: $problem) }
        }
    }

    /// Always validates, so typing the saved folder back clears an earlier problem.
    static func commit(_ draft: String, settings: SettingsStore) -> (problem: AccountFolder.Problem?, draft: String) {
        if settings.codex2Folder == nil, draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return (nil, draft) }
        let problem = settings.setCodex2Folder(draft)
        return (problem, problem == nil ? settings.codex2Folder ?? draft : draft)
    }
}

/// The Codex 2 status line under its folder, in fixed words; nil while there is nothing to say.
enum Codex2Status {
    static func resolve(
        problem: AccountFolder.Problem?, folderExists: Bool, row: CodexUsageRow, folderText: String?, age: TimeInterval?
    ) -> (text: String, warning: Bool)? {
        if let problem { return (problem.message, true) }
        guard let folderText else { return (SecondAccountFolder.placeholder, true) }
        if !folderExists { return ("Folder not found", true) }
        if let failure = row.failure {
            if failure == .loginRequired {
                return ("Login required — run CODEX_HOME=\(folderText) codex login", true)
            }
            return (failure.displayMessage, true)
        }
        if row.snapshot != nil {
            return ("OK" + (age.map { " · updated \(UsageFormat.age($0)) ago" } ?? ""), false)
        }
        return row.isRefreshing ? ("Reading usage…", false) : nil
    }
}

/// Settings › Accounts › Claude 2 (B49): the config folder, its status and name.
/// The folder commits on blur, Return or disappearance; Vigil never creates it.
struct SecondClaudeAccountSection: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var store: ClaudeUsageStore
    @ObservedObject var first: ClaudeUsageStore
    @State private var problem: Claude2Folder.Problem?

    private var status: (text: String, warning: Bool)? {
        Self.status(
            enabled: settings.claude2Enabled, problem: problem,
            folderExists: settings.claude2FolderURL.map(UsageSetupCheck.directoryExists) ?? false,
            row: store.row, isPaused: store.isPausedAfterActivity,
            sameLogin: ClaudeUsageRow.isSameLogin(first.row, store.row),
            folderText: settings.claude2Folder, age: store.age
        )
    }

    static func status(
        enabled: Bool, problem: Claude2Folder.Problem?, folderExists: Bool,
        row: ClaudeUsageRow, isPaused: Bool, sameLogin: Bool, folderText: String?, age: TimeInterval?
    ) -> (text: String, warning: Bool)? {
        if let problem { return (problem.message, true) }
        guard enabled else { return nil }
        return Claude2Status.resolve(
            problem: nil, folderExists: folderExists, row: row, isPaused: isPaused,
            sameLogin: sameLogin, folderText: folderText, age: age
        )
    }

    var body: some View {
        let status = status
        AccountRows(account: .claude2, enabled: $settings.claude2Enabled,
                    needsFolder: settings.claude2Folder == nil, status: status) { rows in
            if rows.contains(.name) { AccountNameRows(settings: settings, account: .claude2) }
            if rows.contains(.folder) { SecondAccountFolderField(settings: settings, account: .claude2, problem: $problem) }
        }
    }

    /// Always validates, so typing the saved folder back clears an earlier problem.
    static func commit(_ draft: String, settings: SettingsStore) -> (problem: Claude2Folder.Problem?, draft: String) {
        if settings.claude2Folder == nil, draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return (nil, draft) }
        let problem = settings.setClaude2Folder(draft)
        return (problem, problem == nil ? settings.claude2Folder ?? draft : draft)
    }
}

/// A second account's config folder: the field, optional suggestions (setup only) and Choose….
/// Commits on blur, Return or disappearance; Vigil never creates the folder. Shared by
/// Settings › Accounts and the setup assistant.
struct SecondAccountFolderField: View {
    @ObservedObject var settings: SettingsStore
    let account: AccountRef
    @Binding var problem: AccountFolder.Problem?
    var suggestions: [String] = []
    @FocusState private var focused: Bool
    @State private var draft: String

    init(settings: SettingsStore, account: AccountRef, problem: Binding<AccountFolder.Problem?>, suggestions: [String] = []) {
        self.settings = settings
        self.account = account
        _problem = problem
        self.suggestions = suggestions
        _draft = State(initialValue: Self.saved(account, settings) ?? "")
    }

    private static func saved(_ account: AccountRef, _ settings: SettingsStore) -> String? {
        account == .codex2 ? settings.codex2Folder : settings.claude2Folder
    }

    var body: some View {
        let title = account.title
        LabeledContent("Config folder") {
            HStack {
                TextField("Config folder", text: $draft, prompt: Text(SecondAccountFolder.placeholder))
                    .labelsHidden()
                    .focused($focused)
                    .onChange(of: focused) { _, focused in if !focused { commit() } }
                    .onSubmit(commit)
                    .onDisappear(perform: commit)
                    .accessibilityLabel("\(title) config folder")
                if !suggestions.isEmpty {
                    Menu("Suggestions") {
                        ForEach(suggestions, id: \.self) { folder in
                            Button(folder) { draft = folder; commit() }
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("\(title) folder suggestions")
                }
                Button("Choose…") { chooseFolder() }
                    .accessibilityLabel("Choose \(title) config folder")
            }
        }
        // Another window (Settings or setup) saved a folder: show it unless the user is typing here.
        .onChange(of: Self.saved(account, settings)) { _, saved in
            if !focused, let saved { draft = saved }
        }
    }

    private func commit() {
        (problem, draft) = account == .codex2
            ? SecondCodexAccountSection.commit(draft, settings: settings)
            : SecondClaudeAccountSection.commit(draft, settings: settings)
    }

    private func chooseFolder() {
        guard let window = NSApp.keyWindow else { return }
        let url = account == .codex2 ? settings.codex2FolderURL : settings.claude2FolderURL
        let panel = AccountFolderPicker.make(directory: url ?? settings.userHome)
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            draft = url.path
            commit()
        }
    }
}

/// Words for a second account with no folder chosen yet.
enum SecondAccountFolder {
    static let placeholder = "Choose a folder"
    static let chooseFirst = "Choose a folder first"
}

enum AccountFolderPicker {
    @MainActor static func make(directory: URL) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = directory
        return panel
    }
}

/// An account's menu-bar badge (B49 Phase 4b): Default, None, up to two typed characters, or a
/// symbol. Saved as you choose or type; an empty text badge is Default.
struct AccountBadgePicker: View {
    @ObservedObject var settings: SettingsStore
    let account: AccountRef
    let accessibility: String
    @State private var choice: Choice
    @State private var text: String
    @State private var showsSymbols = false

    enum Choice: Hashable {
        case `default`, none, text, more
        case symbol(String)
    }

    init(settings: SettingsStore, account: AccountRef, accessibility: String) {
        self.settings = settings
        self.account = account
        self.accessibility = accessibility
        switch settings.menuBarAccountBadges[account] ?? .default {
        case .default: _choice = State(initialValue: .default); _text = State(initialValue: "")
        case .none: _choice = State(initialValue: .none); _text = State(initialValue: "")
        case .text(let value): _choice = State(initialValue: .text); _text = State(initialValue: value)
        case .symbol(let name): _choice = State(initialValue: .symbol(name)); _text = State(initialValue: "")
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            if choice == .text {
                TextField("", text: $text, prompt: Text("A"))
                    .labelsHidden()
                    .frame(width: 34)
                    .accessibilityLabel(accessibility + " text")
                    .onChange(of: text) { _, value in
                        let normalized = MenuBarAccountBadge.normalizedText(value) ?? ""
                        if normalized != value { text = normalized }
                        apply()
                    }
            }
            Picker(accessibility, selection: $choice) {
                Text(defaultTitle).tag(Choice.default)
                Text("None").tag(Choice.none)
                Text("Text").tag(Choice.text)
                Divider()
                ForEach(menuSymbols, id: \.self) { name in
                    Label(Self.symbolTitle(name), systemImage: name).tag(Choice.symbol(name))
                }
                Divider()
                Text("More…").tag(Choice.more)
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel(accessibility)
            .onChange(of: choice) { old, new in
                if new == .more { choice = old; showsSymbols = true } else { apply() }
            }
            .symbolPickerSheet(isPresented: $showsSymbols, current: currentSymbol) { choice = .symbol($0) }
        }
    }

    private var currentSymbol: String? {
        if case .symbol(let name) = choice { name } else { nil }
    }

    /// The quick picks, plus a chosen symbol from More… so the menu can show it.
    private var menuSymbols: [String] {
        MenuBarAccountBadge.symbols + (currentSymbol.map { MenuBarAccountBadge.symbols.contains($0) ? [] : [$0] } ?? [])
    }

    private var defaultTitle: String {
        MenuBarAccountBadge.defaultTag(account).map { "Default (\($0))" } ?? "Default (none)"
    }

    static func symbolTitle(_ name: String) -> String {
        name.replacingOccurrences(of: ".fill", with: "").capitalized
    }

    private func apply() {
        let badge: MenuBarAccountBadge = switch choice {
        case .default: .default
        case .none: .none
        case .text: .text(text)
        case .more: .default
        case .symbol(let name): .symbol(name)
        }
        settings.setBadge(badge, for: account)
    }
}

/// The Claude 2 status line under its folder, in fixed words; nil while there is nothing to say.
enum Claude2Status {
    static func resolve(
        problem: Claude2Folder.Problem?, folderExists: Bool, row: ClaudeUsageRow, isPaused: Bool,
        sameLogin: Bool, folderText: String?, age: TimeInterval?
    ) -> (text: String, warning: Bool)? {
        if let problem { return (problem.message, true) }
        guard let folderText else { return (SecondAccountFolder.placeholder, true) }
        if !folderExists { return ("Folder not found", true) }
        if sameLogin { return ("Same login as Claude — check the folder", true) }
        if isPaused { return ("Paused after unexpected activity", true) }
        if let failure = row.failure {
            if failure == .loginRequired {
                return ("Login required — run CLAUDE_CONFIG_DIR=\(folderText) claude and /login", true)
            }
            return (failure.displayMessage, true)
        }
        if row.snapshot != nil {
            return ("OK" + (age.map { " · updated \(UsageFormat.age($0)) ago" } ?? ""), false)
        }
        return row.isRefreshing ? ("Reading usage…", false) : nil
    }
}

/// The per-type notification switches shared by Settings › Notifications and the setup assistant.
@MainActor
enum NotificationKind: CaseIterable {
    case needsYou, usageHigh, usageReset, resetExpiry, providerIncident

    /// The usage kinds; "When an agent needs you" sits alone in its own section.
    static let usage: [NotificationKind] = [.usageHigh, .usageReset, .resetExpiry, .providerIncident]

    var title: String {
        switch self {
        case .needsYou: "When an agent needs you"
        case .usageHigh: "When a limit is high"
        case .usageReset: "When a high limit resets"
        case .resetExpiry: "A day before a banked Codex reset expires"
        case .providerIncident: "Provider incidents"
        }
    }

    var setting: ReferenceWritableKeyPath<SettingsStore, Bool> {
        switch self {
        case .needsYou: \.notifyNeedsYou
        case .usageHigh: \.notifyUsageHigh
        case .usageReset: \.notifyUsageReset
        case .resetExpiry: \.notifyResetExpiry
        case .providerIncident: \.notifyProviderIncident
        }
    }
}

/// Settings › Notifications (cycle 5). Nothing here asks for permission except Allow….
struct NotificationSettings: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var access: NotificationAccess

    static let systemSettingsURL = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"

    /// The permission hint only matters until macOS has asked.
    static func footer(_ permission: NotificationPermission) -> String {
        let base = "Silent banners that follow Focus."
        return permission == .notAllowedYet ? "\(base) macOS asks once, when you click Allow…" : base
    }

    private var status: String {
        switch access.permission {
        case .notAllowedYet: "Not allowed yet"
        case .allowed: "Allowed"
        case .offInSystemSettings: "Off in System Settings"
        case .unavailable: "Needs Vigil.app"
        }
    }

    var body: some View {
        Section {
            Toggle("Allow notifications", isOn: $settings.notificationsEnabled)
                .settingsAnchor("allowNotifications")
        } footer: {
            Text("Also hides the agent sleep countdown notification.").settingsFooter()
        }
        Group {
            if settings.notificationsEnabled {
                if access.permission != .allowed {
                    Section {
                        LabeledContent("Notifications") {
                            HStack {
                                Text(status).foregroundStyle(.secondary)
                                switch access.permission {
                                case .notAllowedYet:
                                    Button("Allow…") { access.allow() }
                                case .offInSystemSettings:
                                    Button("Open System Settings…") { Self.openSystemSettings() }
                                case .allowed, .unavailable:
                                    EmptyView()
                                }
                            }
                        }
                    } footer: {
                        Text(Self.footer(access.permission)).settingsFooter()
                    }
                }
                Section {
                    Toggle(NotificationKind.needsYou.title, isOn: $settings.notifyNeedsYou)
                        .settingsAnchor("notifyNeedsYou")
                } header: {
                    Text("Agents")
                } footer: {
                    Text("Once per wait. An agent working for another agent shows on its top-level row.").settingsFooter()
                }
                Section {
                    Toggle(NotificationKind.usageHigh.title, isOn: $settings.notifyUsageHigh)
                        .settingsAnchor("notifyUsageHigh")
                    Picker("High at", selection: $settings.notifyUsageThreshold) {
                        ForEach(NotificationPrefs.availableThresholds, id: \.self) { Text(MenuLabels.percent($0)).tag($0) }
                    }
                    .disabled(!settings.notifyUsageHigh)
                    .settingsAnchor("notifyUsageThreshold")
                    Toggle(NotificationKind.usageReset.title, isOn: $settings.notifyUsageReset)
                        .settingsAnchor("notifyUsageReset")
                    Toggle(NotificationKind.resetExpiry.title, isOn: $settings.notifyResetExpiry)
                        .settingsAnchor("notifyResetExpiry")
                    Toggle(NotificationKind.providerIncident.title, isOn: $settings.notifyProviderIncident)
                        .help("When OpenAI or Anthropic report Codex or Claude degraded or down, and when it recovers. Antigravity and Devin aren’t covered.")
                        .settingsAnchor("notifyProviderIncident")
                } header: {
                    Text("Usage")
                } footer: {
                    Text("Uses fresh readings only.").settingsFooter()
                }
                Section("Keep Awake") {
                    Toggle("5 minutes before a timed hold ends", isOn: $settings.notifyHoldEnding)
                        .settingsAnchor("notifyHoldEnding")
                    Toggle("When a timed hold ends but agents keep the Mac awake", isOn: $settings.notifyHoldEndedAwake)
                        .settingsAnchor("notifyHoldEndedAwake")
                }
            }
        }
        .onAppear { access.refresh() }
    }

    /// Vigil's own page in Notifications settings, or the Notifications page if that fails.
    static func openSystemSettings() {
        for text in ["\(systemSettingsURL)?id=\(NotificationClients.bundleID)", systemSettingsURL] {
            if let url = URL(string: text), NSWorkspace.shared.open(url) { return }
        }
    }
}

extension Text {
    func settingsFooter() -> some View {
        font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Saves as you type. Trimming and resetting change only what is stored, never the field.
struct NicknameField: View {
    @ObservedObject var settings: SettingsStore
    let account: AccountRef
    let title: String
    let accessibility: String
    @State private var draft: String

    init(settings: SettingsStore, account: AccountRef, title: String, accessibility: String) {
        self.settings = settings
        self.account = account
        self.title = title
        self.accessibility = accessibility
        _draft = State(initialValue: settings.nicknames[account] ?? "")
    }

    var body: some View {
        TextField(title, text: $draft, prompt: Text(AccountNickname.displayLabel(for: account, nickname: nil)))
            .accessibilityLabel(accessibility)
            .onChange(of: draft) { _, draft in settings.setNickname(draft, for: account) }
    }
}

private struct LowBatteryOptions: View {
    @ObservedObject var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Check agents every", selection: $settings.lowBatteryPollInterval) {
                        ForEach(LowBatteryCustom.availablePollIntervals, id: \.self) { Text(MenuLabels.seconds($0)).tag($0) }
                    }
                    Picker("Refresh usage every", selection: $settings.lowBatteryUsageCadence) {
                        ForEach(LowBatteryCustom.availableUsageCadences, id: \.self) { Text(MenuLabels.minutes($0)).tag($0) }
                    }
                    Picker("Stay awake at most", selection: $settings.lowBatteryGraceCap) {
                        ForEach(LowBatteryCustom.availableGraceCaps, id: \.self) { Text(MenuLabels.minutes($0)).tag($0) }
                    }
                } footer: {
                    Text("Used while low battery mode is on. Never faster than your normal settings. “Stay awake at most” also caps the tracking-lost wait.").settingsFooter()
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("Restore Defaults") { settings.restoreLowBatteryDetailDefaults() }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 400)
        .navigationTitle("Low Battery Mode Options")
        .onExitCommand { dismiss() }
    }
}

private struct MenuBarSettingsPreview: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var threads: ThreadStore
    @ObservedObject var codex: CodexUsageStore
    @ObservedObject var claude: ClaudeUsageStore
    /// Observed so the preview follows the second account's row too.
    @ObservedObject var claude2: ClaudeUsageStore
    @ObservedObject var antigravity: AntigravityUsageStore
    @ObservedObject var devin: DevinUsageStore

    var body: some View {
        let presentation = livePresentation(settings: settings, threads: threads, codex: codex, claude: claude)
        Image(nsImage: MenuBarImageRenderer.image(for: presentation, height: 24))
            .accessibilityLabel("Menu bar preview")
            .accessibilityValue(presentation.accessibilityValue)
    }
}

/// What the status item shows right now, resolved the way `MenuBarPresenter` does.
@MainActor private func livePresentation(
    settings: SettingsStore, threads: ThreadStore, codex: CodexUsageStore, claude: ClaudeUsageStore
) -> MenuBarPresentation {
    MenuBarReadoutFormatter.resolve(MenuBarInputAdapter.input(
        threads: threads, codex: codex, claude: claude, settings: settings, now: threads.relativeTime.now
    ))
}

/// The preview row's ⓘ: explains the live readout, so it observes the same stores as the preview.
private struct MenuBarReadingHelpButton: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var threads: ThreadStore
    @ObservedObject var codex: CodexUsageStore
    @ObservedObject var claude: ClaudeUsageStore
    @ObservedObject var claude2: ClaudeUsageStore
    @ObservedObject var antigravity: AntigravityUsageStore
    @ObservedObject var devin: DevinUsageStore

    var body: some View {
        HelpButton(label: MenuBarReadingHelp.buttonLabel) {
            MenuBarReadingHelp(presentation: livePresentation(settings: settings, threads: threads, codex: codex, claude: claude))
        }
    }
}

/// "Codex 2 Weekly", "Claude Opus weekly": a limit named without nicknames.
@MainActor private func limitTitle(_ limit: MenuBarLimit, settings: SettingsStore) -> String {
    var model: String?
    if case .window(.model(let id)) = limit.kind {
        let store = limit.account == .claude2 ? settings.claude2Store : settings.claudeStore
        model = store.row.snapshot?.models.first { $0.id == id }?.displayName
    }
    if case .window(.bucket(let id)) = limit.kind { model = settings.antigravityStore.row.snapshot?.buckets.first { $0.id == id }?.label }
    return "\(accountTitle(limit.account)) \(limit.menuLabel(modelName: model))"
}

private func accountTitle(_ account: AccountRef) -> String { account.title }

/// Keep Awake › Keep-Awake Menu: the timed choices the panel's Awake line and the right-click menu offer.
struct HoldPresetsSection: View {
    @ObservedObject var settings: SettingsStore
    @State private var until = false
    @State private var text = ""
    @State private var time = HoldEntry.startTime(now: Date())
    @FocusState private var fieldFocused: Bool

    static let footer = "The timed choices when you click the Awake line. Automatic, Until I dismiss and Custom… are always there."

    var body: some View {
        let choice = HoldEntry.choice(until: until, text: text, time: time)
        Section {
            ForEach(settings.holdPresets, id: \.self) { preset in
                LabeledContent(preset.label) {
                    Button { settings.remove(holdPreset: preset) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .frame(width: MenuBarLimitList.buttonSize, height: MenuBarLimitList.buttonSize)
                        .contentShape(Rectangle())
                        .accessibilityLabel("Remove \(preset.label)")
                        .help("Remove from the menu")
                }
            }
            HStack(spacing: 6) {
                HoldEntry(until: $until, text: $text, time: $time, fieldFocused: $fieldFocused)
                Spacer()
                Button("Add") {
                    if let choice { settings.add(holdPreset: choice) }
                    text = ""
                }
                .disabled(choice.map(settings.canAdd(holdPreset:)) != true)
                .accessibilityLabel("Add to the keep-awake menu")
            }
            .settingsAnchor("holdPresets")
        } header: {
            Text("Keep-Awake Menu")
        } footer: {
            Text(Self.footer).settingsFooter()
        }
    }
}

/// Saved limits remain editable even when their account is off or the model is unreported.
struct MenuBarLimitList: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var claude: ClaudeUsageStore
    @ObservedObject var claude2: ClaudeUsageStore
    @ObservedObject var antigravity: AntigravityUsageStore
    @State private var selection: MenuBarLimit?

    static let ruleFooter = "Each limit uses the Show usage setting above unless you pick its own rule here."
    static func defaultRuleLabel(_ rule: MenuBarShowUsage) -> String { "Default (\(rule.label))" }

    static let rowHeight: CGFloat = 48
    /// The add and remove buttons' click area; their glyphs keep their size.
    static let buttonSize: CGFloat = 24
    var rows: [MenuBarLimit] { settings.menuBarLimits.keys.sorted() }

    func additions(for account: AccountRef) -> [MenuBarLimit] {
        var kinds: [MenuBarLimit.Kind] = [.window(.fiveHour), .window(.weekly), .highest]
        if account == .antigravity {
            kinds = [.highest] + antigravity.visibleBuckets.filter { $0.window != nil }.map { .window($0.kind) }
        }
        if account == .devin { kinds = [.window(.weekly)] }
        if account.provider == .claude {
            kinds += (account == .claude2 ? claude2 : claude).row.snapshot?.models.map { .window(.model($0.id)) } ?? []
        }
        return kinds.map { MenuBarLimit(account, $0) }.filter { !settings.menuBarLimits.keys.contains($0) }.sorted()
    }

    func detail(for limit: MenuBarLimit) -> String? {
        if !settings.isEnabled(limit.account) { return "Off" }
        if case .window(.model(let id)) = limit.kind,
           (limit.account == .claude2 ? claude2 : claude).row.snapshot?.models.contains(where: { $0.id == id }) != true {
            return "Not reported now"
        }
        if case .window(.bucket(let id)) = limit.kind {
            if let group = antigravity.group(for: id), !antigravity.visibility.includes(group) { return "Hidden in Accounts" }
            if !antigravity.visibleBuckets.contains(where: { $0.id == id }) { return "Not reported now" }
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(selection: $selection) {
                if rows.isEmpty {
                    Text("No limits selected").foregroundStyle(.secondary)
                        .frame(height: Self.rowHeight)
                }
                ForEach(rows, id: \.self) { limit in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(limitTitle(limit, settings: settings)).lineLimit(1)
                            if let detail = detail(for: limit) {
                                Text(detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .help(limitTitle(limit, settings: settings))
                        Spacer(minLength: 8)
                        Picker("\(limitTitle(limit, settings: settings)) rule", selection: Binding<MenuBarShowUsage?>(
                            get: { settings.menuBarLimits[limit] ?? nil },
                            set: { settings.setRule($0, for: limit) }
                        )) {
                            Text(Self.defaultRuleLabel(settings.menuBarShowUsage)).tag(MenuBarShowUsage?.none)
                            ForEach(MenuBarShowUsage.allCases, id: \.self) { rule in
                                Text(rule.label).tag(Optional(rule))
                            }
                        }
                        .labelsHidden()
                        .frame(width: 220)
                    }
                    .frame(height: Self.rowHeight)
                    .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                    .tag(limit)
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            .environment(\.defaultMinListRowHeight, Self.rowHeight)
            .contentMargins(0, for: .scrollContent)
            .scrollDisabled(true)
            .frame(height: CGFloat(max(1, rows.count)) * Self.rowHeight + 4)
            HStack(spacing: 12) {
                Menu {
                    ForEach(settings.enabledAccounts, id: \.self) { account in
                        Menu(account.title) {
                            ForEach(additions(for: account), id: \.self) { limit in
                                Button(limitTitle(limit, settings: settings)) { settings.toggle(limit); selection = limit }
                            }
                        }
                        .disabled(additions(for: account).isEmpty)
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .frame(width: Self.buttonSize, height: Self.buttonSize)
                .contentShape(Rectangle())
                .accessibilityLabel("Add usage limit")
                .disabled(settings.enabledAccounts.allSatisfy { additions(for: $0).isEmpty })
                .help(settings.allAccountsOff ? "Turn on an account in Settings › Accounts" : "Add a usage limit")
                Button {
                    if let selection, settings.menuBarLimits.keys.contains(selection) { settings.toggle(selection) }
                    selection = nil
                } label: {
                    Image(systemName: "minus")
                        .frame(width: Self.buttonSize, height: Self.buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove selected usage limit")
                .disabled(selection == nil)
            }
            .padding(8)
        }
        .onChange(of: rows) { _, rows in
            if let selection, !rows.contains(selection) { self.selection = nil }
        }
    }
}

/// Wrapping text that fills its column.
private func helpText(_ text: String) -> some View {
    Text(text)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
}

/// The preview row's ⓘ popover: the live readout, then one plain sentence for each visible part.
struct MenuBarReadingHelp: View {
    let presentation: MenuBarPresentation

    static let buttonLabel = "How to read the menu bar"
    static let title = "Reading your menu bar"
    static let width: CGFloat = 380

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(Self.title).font(.headline)
            readout
            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 8) {
                ForEach(Array(MenuBarHelpDescription.lines(presentation).enumerated()), id: \.offset) { _, line in
                    GridRow {
                        term(line.term)
                        helpText(line.text)
                    }
                }
            }
            helpText(MenuBarHelpDescription.footer).foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(16)
        .frame(width: Self.width, alignment: .leading)
    }

    /// The full readout; scrolls sideways when it is wider than the popover.
    @ViewBuilder private var readout: some View {
        let image = MenuBarImageRenderer.image(for: presentation, height: 24)
        let framed = Image(nsImage: image)
            .padding(.horizontal, 10).padding(.vertical, 2)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel("Menu bar now")
            .accessibilityValue(presentation.accessibilityValue)
        if image.size.width + 20 > Self.width - 32 {
            ScrollView(.horizontal) { framed }
        } else {
            framed
        }
    }

    @ViewBuilder private func term(_ term: MenuBarHelpDescription.Line.Term) -> some View {
        switch term {
        case .slot(let slot): Image(nsImage: partImage(slots: [slot], status: false)).accessibilityHidden(true)
        case .status: Image(nsImage: partImage(slots: [], status: true)).accessibilityHidden(true)
        case .text(let text): Text(text).bold()
        }
    }

    /// One part of the readout, drawn exactly as the bar draws it.
    private func partImage(slots: [MenuBarSlot], status: Bool) -> NSImage {
        var part = presentation
        part.slots = slots
        part.showsStatus = status
        if !status { part.count = nil }
        return MenuBarImageRenderer.image(for: part, height: 18)
    }
}

/// A borderless ⓘ that opens a help popover, scrolling once it would be taller than `maxHeight`.
private struct HelpButton<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content
    @State private var isShown = false
    @State private var height: CGFloat = 0
    private let maxHeight: CGFloat = 520

    init(label: String, @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.content = content
    }

    var body: some View {
        Button { isShown = true } label: { Image(systemName: "info.circle") }
            .buttonStyle(.borderless)
            .help(label)
            .accessibilityLabel(label)
            .popover(isPresented: $isShown, arrowEdge: .bottom) {
                ScrollView {
                    content().onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                }
                .frame(height: height == 0 ? nil : min(height, maxHeight))
            }
    }
}

private struct ClosedLidSettings: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var controller: ClosedLidController

    var body: some View {
        Section {
            Toggle("Keep awake with the lid closed", isOn: $settings.closedLidProtection)
                .settingsAnchor("closedLid")
            ClosedLidSetupRow(settings: settings, controller: controller)
        } header: {
            Text("Closed Lid")
        } footer: {
            Text("Lets agents keep working with the lid closed. When Vigil lets go, it puts the Mac to sleep, as closing the lid would.").settingsFooter()
        }
        // Someone opening Settings may have just installed the rule; retry quickly again.
        .onAppear { controller.resetRetryBackoff() }
    }
}

/// The closed-lid state and its setup actions, shared by Settings › Keep Awake › Closed Lid and
/// the setup assistant so the two never drift.
struct ClosedLidSetupRow: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var controller: ClosedLidController
    @StateObject private var setup: ClosedLidSetup
    @State private var copied = false

    /// `user` is the account the sudoers rule names; injected in tests.
    init(settings: SettingsStore, controller: ClosedLidController, user: String = NSUserName()) {
        self.settings = settings
        self.controller = controller
        _setup = StateObject(wrappedValue: ClosedLidSetup(controller: controller, user: user))
    }

    /// The state line while protection is on; nil when there is nothing to say.
    static func stateLine(_ state: ClosedLidState) -> (text: String, warning: Bool)? {
        switch state {
        case .off: nil
        case .inactive, .active: ("Ready", false)
        case .setupNeeded: ("Needs a one-time admin step", true)
        case .unavailable: state.displayLine.map { ($0, true) }
        }
    }

    var body: some View {
        Group {
            if settings.closedLidProtection, let line = Self.stateLine(controller.state) {
                HStack {
                    Label(line.text, systemImage: line.warning ? "exclamationmark.triangle.fill" : "checkmark.circle")
                        .foregroundStyle(line.warning ? Color.orange : Color.secondary)
                    Spacer()
                    if setup.isRunning {
                        ProgressView().controlSize(.small)
                    } else if controller.state == .setupNeeded {
                        Button("Check Again") { controller.recheck() }
                        if let rule = ClosedLidController.sudoersRule(user: setup.user) {
                            Button("Set Up…") {
                                ClosedLidSetupConfirmation.present(ClosedLidSetupConfirmation.installAlert(rule: rule)) { setup.install() }
                            }
                        }
                    }
                }
                if controller.state == .setupNeeded {
                    if let command = ClosedLidController.setupCommand(user: setup.user) {
                        HStack {
                            Text("or copy the Terminal command").font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Button(copied ? "Copied" : "Copy Command") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(command, forType: .string)
                                copied = true
                            }
                            .controlSize(.small)
                        }
                    } else {
                        Text(ClosedLidController.badUserNameLine).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if let message = setup.message {
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }
            if setup.ruleExists {
                LabeledContent("Admin setup") {
                    Button("Remove Setup…") {
                        ClosedLidSetupConfirmation.present(ClosedLidSetupConfirmation.removeAlert()) { setup.remove() }
                    }
                    .disabled(setup.removeDisabled)
                    .help(controller.enabled ? ClosedLidSetup.removeHint : "Delete \(ClosedLidController.rulePath)")
                }
                if controller.enabled {
                    Text(ClosedLidSetup.removeHint).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { setup.refresh() }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let shortcut: PanelShortcutController
    private let setPolicy: (NSApplication.ActivationPolicy) -> Void
    private let presentWindow: (NSWindow) -> Void
    private var keyMonitor: Any?
    private var recordingSubscription: AnyCancellable?
    private let tabs = SettingsTabViewController()
    let search = SettingsSearch()

    init(settings: SettingsStore, shortcut: PanelShortcutController, notificationAccess: NotificationAccess,
         runSetup: @escaping () -> Void = {},
         setPolicy: @escaping (NSApplication.ActivationPolicy) -> Void = { _ = NSApp.setActivationPolicy($0) },
         presentWindow: @escaping (NSWindow) -> Void = { SettingsWindowController.present($0) }) {
        self.shortcut = shortcut
        self.setPolicy = setPolicy
        self.presentWindow = presentWindow
        let size = SettingsPane.general.size
        let window = SettingsWindow(contentRect: NSRect(origin: .zero, size: size),
                                    styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.delegate = self
        search.selectPane = { [weak self] pane in self?.select(pane) }
        window.onSlash = { [weak self] in self?.search.open() }
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        let searchView = NSHostingView(rootView: SettingsSearchButton(search: search))
        searchView.frame = NSRect(x: 0, y: 0, width: 44, height: 40)
        accessory.view = searchView
        window.addTitlebarAccessoryViewController(accessory)
        window.searchHitView = searchView
        window.onSearchClick = { [weak self] in
            guard let search = self?.search else { return }
            search.isExpanded ? search.collapse() : search.open()
        }
        for pane in SettingsPane.allCases {
            let host = NSHostingController(rootView: SettingsView(
                settings: settings, shortcut: shortcut, notificationAccess: notificationAccess,
                recordShortcut: { [weak self] in self?.beginRecording() }, pane: pane, runSetup: runSetup
            ).environment(search))
            host.sizingOptions = []
            host.title = pane.rawValue
            host.preferredContentSize = pane.size
            host.view.frame.size = pane.size
            let item = NSTabViewItem(viewController: host)
            item.label = pane.rawValue
            item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.rawValue)
            tabs.addTabViewItem(item)
        }
        tabs.willSelect = { [weak self] in
            self?.window?.makeFirstResponder(nil)
            self?.cancelRecording()
        }
        window.contentViewController = tabs
        window.toolbarStyle = .preference
        window.title = SettingsPane.general.rawValue
        window.setContentSize(size)
        window.center()
        recordingSubscription = shortcut.$isRecording.sink { [weak self] recording in
            if !recording { self?.removeMonitor() }
        }

    }

    var selectedPane: SettingsPane { SettingsPane.allCases[tabs.selectedTabViewItemIndex] }
    func select(_ pane: SettingsPane) {
        tabs.selectedTabViewItemIndex = SettingsPane.allCases.firstIndex(of: pane) ?? 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// An app that turns regular while already active joins the end of the Cmd-Tab list.
    /// Handing focus to the Dock and taking it back moves Vigil to the front.
    static func present(_ window: NSWindow) {
        settingsLog.notice("present: active \(NSApp.isActive, privacy: .public)")
        // Already key: nothing to bring forward, and no flicker through the Dock.
        if window.isKeyWindow, NSApp.isActive { window.makeKeyAndOrderFront(nil); return }
        guard NSApp.isActive,
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            activateThenFront(window); return
        }
        window.makeKeyAndOrderFront(nil)
        dock.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { activateThenFront(window) }
    }

    /// Cooperative activation can be refused or late: order the window front only once Vigil is
    /// active, and if it still is not after 300 ms, at least show Settings above other apps.
    private static func activateThenFront(_ window: NSWindow) {
        NSApp.activate()
        settingsLog.notice("activate requested: active \(NSApp.isActive, privacy: .public)")
        final class Wait { var token: NSObjectProtocol?; var done = false }
        let wait = Wait()
        let front: @MainActor (String) -> Void = { step in
            guard !wait.done else { return }
            wait.done = true
            if let token = wait.token { NotificationCenter.default.removeObserver(token) }
            window.makeKeyAndOrderFront(nil)
            if !NSApp.isActive { window.orderFrontRegardless() }
            settingsLog.notice("front after \(step, privacy: .public): active \(NSApp.isActive, privacy: .public)")
        }
        if NSApp.isActive { front("already active"); return }
        wait.token = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { front("didBecomeActive") } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { front("timeout") }
    }

    func show() {
        guard let window else { return }
        setPolicy(.regular)
        presentWindow(window)
    }

    private func beginRecording() {
        guard let window, window.isKeyWindow, !ModalAlertState.isRunning else { return }
        shortcut.beginRecording()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, let window, window.isKeyWindow, event.window === window, self.shortcut.isRecording else { return false }
                return self.shortcut.record(keyCode: UInt32(event.keyCode), flags: event.modifierFlags,
                                            key: event.charactersIgnoringModifiers ?? "")
            }
            return consumed ? nil : event
        }
    }

    private func removeMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func windowWillClose(_ notification: Notification) {
        search.collapse()
        window?.makeFirstResponder(nil)
        cancelRecording()
        setPolicy(.accessory)
    }
    func windowDidResignKey(_ notification: Notification) { cancelRecording() }
    func cancelRecording() {
        removeMonitor()
        shortcut.cancelRecording()
    }
}

/// Toolbar tabs. A switch stops shortcut recording, then resizes the window to the pane's
/// fixed size with the top edge fixed and shows the pane name as the title. In a visible window
/// the frame and a short crossfade run together, as in Apple's own settings windows; with Reduce
/// Motion, or while hidden, the switch is instant.
final class SettingsTabViewController: NSTabViewController {
    static let resizeDuration: TimeInterval = 0.2
    static let fadeDuration: TimeInterval = 0.15
    static func animates(windowVisible: Bool, reduceMotion: Bool) -> Bool { windowVisible && !reduceMotion }

    var willSelect: () -> Void = {}
    override init(nibName: NSNib.Name?, bundle: Bundle?) {
        super.init(nibName: nibName, bundle: bundle)
        tabStyle = .toolbar
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var animates: Bool {
        Self.animates(windowVisible: view.window?.isVisible ?? false,
                      reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    override func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        willSelect()
        transitionOptions = animates ? [.crossfade, .allowUserInteraction] : []
        super.tabView(tabView, willSelect: tabViewItem)
    }

    override func transition(from fromViewController: NSViewController, to toViewController: NSViewController,
                             options: NSViewController.TransitionOptions = [], completionHandler completion: (() -> Void)? = nil) {
        // AppKit calls transition and its completion handler on the main thread, so passing the
        // handler as Sendable is safe; nonisolated(unsafe) only silences the check.
        nonisolated(unsafe) let completion = completion
        let handler: (@Sendable () -> Void)? = completion == nil ? nil : { @Sendable () -> Void in completion?() }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            super.transition(from: fromViewController, to: toViewController, options: options, completionHandler: handler)
        }
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let tabViewItem, let window = view.window,
              let pane = SettingsPane(rawValue: tabViewItem.label) else { return }
        window.title = pane.rawValue
        fit(pane.size)
    }

    /// Resizes the window to a content size with its top edge fixed: animated in a visible
    /// window, instant with Reduce Motion or while hidden. A short screen caps the height at its
    /// visible area; the Form scrolls the rest.
    func fit(_ size: CGSize) {
        guard let window = view.window else { return }
        var size = size
        if let visible = window.screen?.visibleFrame {
            let chrome = window.frame.height - window.contentRect(forFrameRect: window.frame).height
            size.height = min(size.height, visible.height - chrome)
        }
        // Keep the tab controller’s preferred size in step with the screen-capped frame.
        if tabViewItems.indices.contains(selectedTabViewItemIndex) {
            tabViewItems[selectedTabViewItemIndex].viewController?.preferredContentSize = size
        }
        let current = window.contentRect(forFrameRect: window.frame).size
        guard current != size else { return }
        var frame = window.frame
        frame.size.width += size.width - current.width
        frame.size.height += size.height - current.height
        frame.origin.y -= size.height - current.height
        guard animates else { return window.setFrame(frame, display: true) }
        // Not setFrame(_:display:animate:), which blocks the main thread until done,
        // so the crossfade would only show after the resize.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.resizeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(frame, display: true)
        }
    }
}

private final class SettingsWindow: NSWindow {
    /// "/" with no text field focused opens Settings search.
    var onSlash: () -> Void = {}
    /// The titlebar can claim clicks on the search accessory, so the window routes them itself.
    weak var searchHitView: NSView?
    var onSearchClick: () -> Void = {}

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, let view = searchHitView, view.window === self,
           view.bounds.contains(view.convert(event.locationInWindow, from: nil)) {
            onSearchClick()
            return
        }
        super.sendEvent(event)
    }

    override func keyDown(with event: NSEvent) {
        if event.characters == "/", event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            onSlash()
        } else {
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !ModalAlertState.isRunning, NSApp.modalWindow == nil,
              event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "w": performClose(nil); return true
        case "q": NSApp.terminate(nil); return true
        // There is no main menu, so the text fields get edit commands from here.
        case "x": return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
        case "c": return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
        case "v": return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
        case "a": return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
        case "z": return NSApp.sendAction(Selector(("undo:")), to: nil, from: self)
        default: return super.performKeyEquivalent(with: event)
        }
    }
}
