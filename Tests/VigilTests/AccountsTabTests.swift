import AppKit
import SwiftUI
import Testing
@testable import Vigil

private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    func record(_ name: String) { lock.withLock { calls.append(name) } }
    func count(_ name: String) -> Int { lock.withLock { calls.filter { $0 == name }.count } }
}

private final class MemoryStorage: SettingsStorage {
    static func upgraded() -> MemoryStorage {
        let storage = MemoryStorage()
        storage.values["pollInterval"] = 2.0
        return storage
    }
    var values: [String: Any] = [:]
    var writes: [String] = []
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { writes.append(key); values[key] = value }
}

@MainActor
@Suite("Accounts tab: toggles and fixed pane (CA3)")
struct AccountsTabTests {
    private func settle() async { for _ in 0..<40 { await Task.yield() } }

    private func threads() -> ThreadStore {
        ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(
                create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }))
    }

    private func codex(_ log: ProbeLog) -> CodexUsageStore {
        CodexUsageStore(clock: { ContinuousClock().now }, wallClock: Date.init, probe: { account in
            log.record(account.rawValue)
            let now = Date()
            return CodexUsageSnapshot(limitID: "codex",
                fiveHour: UsageWindow(durationMinutes: 300, usedPercent: 95, resetsAt: nil, observedAt: now),
                weekly: nil, receivedAt: now)
        }, homeCheck: { _ in true })
    }

    private func claude(_ log: ProbeLog) -> ClaudeUsageStore {
        ClaudeUsageStore(clock: { ContinuousClock().now }, probe: {
            log.record("claude")
            let at = Date()
            return ClaudeUsageReading(
                fiveHour: .value(UsageWindow(durationMinutes: 300, usedPercent: 95, resetsAt: nil, observedAt: at)),
                weekly: .notReported, modelScoped: [], legacyModels: [:], account: ClaudeAccountInfo(),
                subscriptionType: nil, receivedAt: at, claudeVersion: nil)
        }, setupCheck: { .init(configExists: true, executableExists: true) })
    }

    @Test("Codex 1 and Claude off: no probe, no menu-bar slot, no notification; on probes again")
    func primariesOff() async {
        let log = ProbeLog()
        let codexStore = codex(log), claudeStore = claude(log)
        let tracker = threads()
        defer { tracker.stop(); codexStore.stop(); claudeStore.stop() }
        let storage = MemoryStorage()
        storage.values[SettingsStore.Key.codexEnabled] = false
        storage.values[SettingsStore.Key.claudeEnabled] = false
        let settings = SettingsStore(storage: storage, threadStore: tracker, codexStore: codexStore, claudeStore: claudeStore)
        #expect(!settings.codexEnabled && !settings.claudeEnabled && Set(storage.writes).isSubset(of: accountDefaultsMigrationKeys))
        for limit in [MenuBarLimit(.codex, .window(.fiveHour)), MenuBarLimit(.claude, .window(.fiveHour))]
            where !settings.menuBarLimits.keys.contains(limit) { settings.toggle(limit) }
        codexStore.start(scheduleTimer: false); claudeStore.start(scheduleTimer: false)
        await settle()
        #expect(log.count("codex") == 0 && log.count("claude") == 0 && log.count("codex2") == 1)
        #expect(codexStore.availability(.codex) == .notSetUp && claudeStore.availability == .notSetUp)
        #expect(!codexStore.refresh(account: .codex) && !claudeStore.refresh())

        let input = MenuBarInputAdapter.input(threads: tracker, codex: codexStore, claude: claudeStore, settings: settings, now: Date())
        #expect(input.codex.availability == .notSetUp && input.codex.windows.isEmpty)
        #expect(input.claude.availability == .notSetUp && input.claude.windows.isEmpty)
        let slots = MenuBarReadoutFormatter.resolve(input).slots.map(\.identity)
        #expect(!slots.contains { if case .window(.codex, _) = $0 { true } else { false } })
        #expect(!slots.contains { if case .window(.claude, _) = $0 { true } else { false } })
        var rules = NotificationRules(notifiedExpiries: [])
        for _ in 0..<2 {
            let result = rules.evaluate(groups: [], healthy: true, accounts: [input.codex, input.claude], hold: .automatic,
                                        prefs: NotificationPrefs(usageThreshold: 50), now: Date())
            #expect(result.post.isEmpty)
        }

        settings.codexEnabled = true
        settings.claudeEnabled = true
        await settle()
        #expect(log.count("codex") == 1 && log.count("claude") == 1)
        #expect(storage.values[SettingsStore.Key.codexEnabled] as? Bool == true)
        let on = MenuBarInputAdapter.input(threads: tracker, codex: codexStore, claude: claudeStore, settings: settings, now: Date())
        #expect(MenuBarReadoutFormatter.resolve(on).slots.contains { $0.identity == .window(.codex, .fiveHour) })

        settings.claudeEnabled = false
        #expect(claudeStore.row.snapshot == nil && storage.values[SettingsStore.Key.claudeEnabled] as? Bool == false)
    }

    @Test("All accounts off: panel wording, no Getting started, refresh reason")
    func allOff() async {
        let log = ProbeLog()
        let codexStore = codex(log), claudeStore = claude(log)
        let tracker = threads()
        defer { tracker.stop(); codexStore.stop(); claudeStore.stop() }
        let settings = SettingsStore(storage: MemoryStorage.upgraded(), threadStore: tracker, codexStore: codexStore, claudeStore: claudeStore)
        #expect(!settings.allAccountsOff)
        settings.codexEnabled = false
        settings.codex2Enabled = false
        settings.claudeEnabled = false
        #expect(settings.allAccountsOff && settings.enabledAccounts.isEmpty)
        codexStore.start(scheduleTimer: false); claudeStore.start(scheduleTimer: false)
        await settle()
        let stores = [claudeStore, settings.claude2Store]
        #expect(!UsageRefresh.canRefresh(codex: codexStore, claude: stores))
        #expect(UsageRefresh.disabledReason(codex: codexStore, claude: stores) == "All accounts are off")
        for gettingStarted in [false, true] {
            #expect(UsageSection.emptyText(gettingStarted: gettingStarted, allAccountsOff: true)
                == "Turn on an account in Settings")
        }
        #expect(UsageSection.emptyText(gettingStarted: true, allAccountsOff: false) == "Usage appears once codex, Claude Code, agy or Devin is set up.")
        #expect(UsageSection.emptyText(gettingStarted: false, allAccountsOff: false)
            == "No usage found. Vigil reads usage locally from codex, Claude Code, agy and Devin when they are installed.")
        // The panel counts "all off" as a usage source, so T3 missing reads "T3 not found".
        let headline = PanelHeadline.make(threads: [], health: .unavailable(error: "missing"), readProblem: .notFound, hasUsageSource: true)
        #expect(headline.kind == .notFound && headline.title != "Getting started")
        #expect(log.count("codex") == 0 && log.count("codex2") == 0 && log.count("claude") == 0)
    }

    @Test("Name placeholders are display names, not raw ids")
    func placeholders() {
        #expect(AccountRef.allCases.map(\.headingTitle) == ["Codex account 1", "Codex account 2", "Claude account 1", "Claude account 2", "Antigravity", "Devin"])
        #expect(AccountRef.allCases.map(\.title) == ["Codex 1", "Codex 2", "Claude", "Claude 2", "Antigravity", "Devin"])
        #expect(!AccountRef.allCases.contains { $0.title == $0.rawValue && $0 != .claude })
    }

    @Test("Enabled accounts remain in stable order")
    func gridAccounts() {
        let log = ProbeLog()
        let tracker = threads()
        defer { tracker.stop() }
        let settings = SettingsStore(storage: MemoryStorage.upgraded(), threadStore: tracker, codexStore: codex(log), claudeStore: claude(log))
        #expect(settings.enabledAccounts == [.codex, .codex2, .claude])
        settings.codex2Enabled = false
        #expect(settings.enabledAccounts == [.codex, .claude])
        settings.claude2Enabled = true
        settings.codexEnabled = false
        #expect(settings.enabledAccounts == [.claude, .claude2])
        settings.claude2Enabled = false
    }
}


extension AccountsTabTests {
    @Test("Fresh install has no enabled accounts or probes; last switch can turn off")
    func freshAccounts() async {
        let log = ProbeLog()
        let codexStore = codex(log), claudeStore = claude(log), tracker = threads()
        defer { tracker.stop(); codexStore.stop(); claudeStore.stop() }
        let settings = SettingsStore(storage: MemoryStorage(), threadStore: tracker, codexStore: codexStore, claudeStore: claudeStore)
        #expect(settings.allAccountsOff)
        codexStore.start(scheduleTimer: false); claudeStore.start(scheduleTimer: false)
        await settle()
        #expect(log.count("codex") + log.count("codex2") + log.count("claude") == 0)
        settings.codexEnabled = true
        await settle()
        #expect(log.count("codex") == 1)
        settings.codexEnabled = false
        #expect(settings.allAccountsOff)
    }

    @Test("Typing the saved folder back clears an earlier folder problem")
    func folderProblemClears() {
        let log = ProbeLog()
        let tracker = threads(), codexStore = codex(log), claudeStore = claude(log)
        let storage = MemoryStorage()
        let settings = SettingsStore(storage: storage, threadStore: tracker, codexStore: codexStore, claudeStore: claudeStore,
                                     userHome: URL(fileURLWithPath: "/tmp/vigil-settings-verify/home"))
        settings.setCodex2Folder("~/.codex-work")
        settings.setClaude2Folder("~/.claude-work")
        let codexSaved = settings.codex2Folder ?? "", claudeSaved = settings.claude2Folder ?? ""
        storage.writes.removeAll()

        #expect(SecondCodexAccountSection.commit("relative", settings: settings) == (.outsideHome, "relative"))
        #expect(SecondClaudeAccountSection.commit("relative", settings: settings) == (.outsideHome, "relative"))
        #expect(SecondCodexAccountSection.commit(codexSaved, settings: settings) == (nil, codexSaved))
        #expect(SecondClaudeAccountSection.commit(claudeSaved + "/", settings: settings) == (nil, claudeSaved))
        #expect(storage.writes.isEmpty)
    }

    @Test("Folder chooser includes dot folders and cannot create folders")
    func folderChooser() {
        let directory = FileManager.default.temporaryDirectory
        let panel = AccountFolderPicker.make(directory: directory)
        #expect(panel.canChooseDirectories && !panel.canChooseFiles)
        #expect(!panel.canCreateDirectories && panel.showsHiddenFiles)
        #expect(!panel.allowsMultipleSelection && panel.directoryURL == directory)
    }
}

extension AccountsTabTests {
    @Test("Settings shows one Add button while an account is off; Setup shows only the switch for Antigravity and Devin")
    func rowsByPlace() {
        func rows(_ account: AccountRef, _ place: AccountLayout.Place = .settings, on: Bool, revealed: Bool = false) -> [AccountLayout.Row] {
            AccountLayout.rows(account, in: place, enabled: on, revealed: revealed)
        }
        for account in [AccountRef.codex, .codex2, .claude, .claude2] { #expect(rows(account, on: false) == [.add]) }
        #expect(rows(.codex, on: true) == [.toggle, .name])
        #expect(rows(.claude, on: true) == [.toggle, .name])
        for account in [AccountRef.codex2, .claude2] {
            #expect(rows(account, on: false, revealed: true) == [.toggle, .folder])
            #expect(rows(account, on: true) == [.toggle, .name, .folder])
        }
        #expect(rows(.antigravity, on: false) == [.add])
        #expect(rows(.antigravity, on: true) == [.toggle, .name, .groups, .note, .clearHistory])
        #expect(rows(.devin, on: false) == [.add])
        #expect(rows(.devin, on: true) == [.toggle, .name, .note, .clearHistory])
        for account in [AccountRef.antigravity, .devin] {
            for on in [false, true] { #expect(rows(account, .setup, on: on) == [.toggle]) }
        }
    }

    @Test("Add buttons name the account; Add turns it on, or reveals the folder first for a second account without one")
    func addButtons() {
        #expect(AccountRef.allCases.map(AccountLayout.addTitle) == [
            "Add Codex account", "Add second Codex account", "Add Claude account", "Add second Claude account",
            "Add Antigravity account", "Add Devin account",
        ])
        let log = ProbeLog()
        let tracker = threads(), codexStore = codex(log), claudeStore = claude(log)
        defer { tracker.stop(); codexStore.stop(); claudeStore.stop() }
        let settings = SettingsStore(storage: MemoryStorage(), threadStore: tracker, codexStore: codexStore, claudeStore: claudeStore,
                                     userHome: URL(fileURLWithPath: "/tmp/vigil-settings-verify/home"))
        let codex1 = Binding(get: { settings.codexEnabled }, set: { settings.codexEnabled = $0 })
        let codex2 = Binding(get: { settings.codex2Enabled }, set: { settings.codex2Enabled = $0 })
        #expect(AccountLayout.add(needsFolder: false, enabled: codex1) == .turnedOn && settings.codexEnabled)

        #expect(settings.codex2Folder == nil)
        #expect(AccountLayout.add(needsFolder: settings.codex2Folder == nil, enabled: codex2) == .revealedFolder)
        #expect(!settings.codex2Enabled)
        #expect(settings.setCodex2Folder("~/.codex-work") == nil)
        #expect(AccountLayout.add(needsFolder: settings.codex2Folder == nil, enabled: codex2) == .turnedOn && settings.codex2Enabled)

        // Off returns to the button and keeps the folder and name.
        settings.setNickname("Work", for: .codex2)
        settings.codex2Enabled = false
        #expect(AccountLayout.rows(.codex2, in: .settings, enabled: settings.codex2Enabled) == [.add])
        #expect(settings.codex2Folder != nil && settings.nicknames[.codex2] == "Work")
        settings.codexEnabled = false
    }
}

@Suite("Antigravity account status")
struct AntigravityStatusTests {
    @Test("Off shows Setup detection or Off; on matches Codex and Claude wording, failures first")
    func resolveTable() {
        func status(enabled: Bool = true, detected: Bool? = nil, exists: Bool? = true, failure: AntigravityUsageError? = nil,
                    snapshot: Bool = false, refreshing: Bool = false, age: TimeInterval? = nil) -> String? {
            AntigravityStatus.resolve(enabled: enabled, detected: detected, executableExists: exists, failure: failure,
                                      hasSnapshot: snapshot, isRefreshing: refreshing, age: age)?.text
        }
        #expect(status(enabled: false, detected: true) == "Found")
        #expect(status(enabled: false, detected: false) == "Not found")
        #expect(status(enabled: false, detected: nil, snapshot: true) == nil)
        #expect(AccountStatusRow.text(status: nil, enabled: false) == "Off")
        #expect(status(exists: false) == "Not set up")
        #expect(status(snapshot: true, age: 120) == "OK · updated \(UsageFormat.age(120)) ago")
        #expect(status(snapshot: true) == "OK")
        #expect(status(refreshing: true) == "Reading usage…")
        #expect(status() == nil)
        let failed = AntigravityStatus.resolve(enabled: true, detected: true, executableExists: false, failure: .protocolFailure,
                                               hasSnapshot: true, isRefreshing: true, age: 60)
        #expect(failed?.text == AntigravityUsageError.protocolFailure.displayMessage && failed?.warning == true)
        #expect(AntigravityStatus.resolve(enabled: true, detected: nil, executableExists: true, failure: nil,
                                          hasSnapshot: true, isRefreshing: false, age: nil)?.warning == false)
    }
}
