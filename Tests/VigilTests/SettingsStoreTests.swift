import AppKit
import Foundation
import Testing
@testable import Vigil

let accountDefaultsMigrationKeys: Set<String> = [
    "accountDefaultsVersion", "codexEnabled", "codex2Enabled", "claudeEnabled", "claude2Enabled",
    "codex2ConfigDirectory", "claude2ConfigDirectory", "setupVersion",
]

private final class MemoryStorage: SettingsStorage {
    static func upgraded() -> MemoryStorage {
        let storage = MemoryStorage()
        storage.values["pollInterval"] = 2.0
        return storage
    }
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    var writes: [String] = []
    func set(_ value: Any?, forKey key: String) { writes.append(key); values[key] = value }
}

private final class StepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock().now
    func now() -> ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ seconds: Int) { lock.withLock { instant += .seconds(seconds) } }
}

private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func record(_ key: String) { lock.withLock { counts[key, default: 0] += 1 } }
    func count(_ key: String) -> Int { lock.withLock { counts[key, default: 0] } }
}

private final class BatteryBox: @unchecked Sendable {
    var reading: BatteryReading?
}

private actor RefreshGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { await withCheckedContinuation { waiters.append($0) } }
    var count: Int { waiters.count }
    func finish() {
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

@MainActor
@Suite("Settings and unified refresh")
struct SettingsStoreTests {
    @Test("CLI force reset defaults off and persists only the user's switch")
    func cliResetSetting() {
        let (threads, codex, claude) = stores()
        let storage = MemoryStorage.upgraded()
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(!settings.cliResetWithoutAsking)
        #expect(storage.values[SettingsStore.Key.cliResetWithoutAsking] == nil)
        settings.cliResetWithoutAsking = true
        #expect(storage.values[SettingsStore.Key.cliResetWithoutAsking] as? Bool == true)
        let reloaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(reloaded.cliResetWithoutAsking)
        reloaded.cliResetWithoutAsking = false
        #expect(storage.values[SettingsStore.Key.cliResetWithoutAsking] as? Bool == false)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func stores(
        clock: StepClock = StepClock(),
        log: CallLog = CallLog(),
        claudeFailure: ClaudeUsageError? = nil,
        battery: BatteryBox = BatteryBox(),
        history: QuotaHistory? = nil
    ) -> (ThreadStore, CodexUsageStore, ClaudeUsageStore) {
        let threads = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(
                create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 }
            )),
            batteryMonitor: BatteryMonitor(reader: { battery.reading }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
        )
        let codex = CodexUsageStore(clock: clock.now, wallClock: Date.init, probe: { account in
            log.record(account.rawValue)
            return CodexUsageSnapshot(limitID: "codex", fiveHour: nil,
                weekly: UsageWindow(durationMinutes: 10_080, usedPercent: 1, resetsAt: nil, observedAt: Date()),
                receivedAt: Date())
        }, history: history)
        let claude = ClaudeUsageStore(clock: clock.now, probe: {
            log.record("claude")
            if let claudeFailure, log.count("claude") == 1 { throw claudeFailure }
            let now = Date()
            return ClaudeUsageReading(
                fiveHour: .notReported, weekly: .notReported, modelScoped: [], legacyModels: [:],
                account: ClaudeAccountInfo(email: "a@example.test"), subscriptionType: "max",
                receivedAt: now, claudeVersion: "2.1.278")
        })
        return (threads, codex, claude)
    }

    @Test("Keep usage history: on by default, persisted, applied to the store; delete removes its files")
    func usageHistorySetting() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-settings-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = UsageHistory(directory: directory)
        let date = Date()
        usage.add(UsageWindow(durationMinutes: 300, usedPercent: 4, resetsAt: date.addingTimeInterval(3_600), observedAt: date),
                  for: QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300), boundary: .start)
        usage.commit()
        let history = QuotaHistory(fileURL: directory.appendingPathComponent("quota-history.json"), usage: usage)
        let (threads, codex, claude) = stores(history: history)
        defer { threads.stop() }
        let storage = MemoryStorage.upgraded()
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.keepUsageHistory && usage.isEnabled)
        settings.keepUsageHistory = false
        #expect(!usage.isEnabled && storage.object(forKey: "keepUsageHistory") as? Bool == false)
        #expect(FileManager.default.fileExists(atPath: usage.rawURL.path))
        usage.isEnabled = true
        _ = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(!usage.isEnabled)
        settings.deleteUsageHistory()
        #expect(!FileManager.default.fileExists(atPath: usage.rawURL.path))
        #expect(!FileManager.default.fileExists(atPath: usage.dailyURL.path))
        #expect(usage.observations(for: QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)).isEmpty)
    }

    @Test("Defaults apply when nothing is stored")
    func defaults() {
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: MemoryStorage.upgraded(), threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.pollInterval == 2)
        #expect(settings.afterAgentsStop == 300)
        #expect(settings.unknownRetry == 600)
        #expect(settings.batteryThreshold == 20)
        #expect(settings.usageCadence == 300)
        #expect(settings.lowBatteryMode == .below(30))
        #expect(settings.lowBatteryCustom == LowBatteryCustom.defaults)
        #expect(codex.cadence == 300 && claude.cadence == 300)
        #expect(threads.lowBatteryMode == .below(30) && threads.lowBatteryGraceCap == 60)
    }

    @Test("Values round-trip through storage and reach the stores")
    func roundTrip() {
        let storage = MemoryStorage.upgraded()
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            settings.pollInterval = 5
            settings.afterAgentsStop = 15 * 60
            settings.unknownRetry = 30 * 60
            settings.batteryThreshold = 5
            settings.usageCadence = 15 * 60
            settings.lowBatteryMode = .onBattery
            settings.lowBatteryPollInterval = 10
            settings.lowBatteryUsageCadence = 3_600
            settings.lowBatteryGraceCap = 300
            #expect(threads.pollInterval == 5)
            #expect(codex.cadence == 900 && claude.cadence == 900)
        }
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let reloaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(reloaded.pollInterval == 5)
        #expect(reloaded.afterAgentsStop == 900)
        #expect(reloaded.unknownRetry == 1_800)
        #expect(reloaded.batteryThreshold == 5)
        #expect(reloaded.usageCadence == 900)
        #expect(reloaded.lowBatteryMode == .onBattery)
        #expect(reloaded.lowBatteryCustom == LowBatteryCustom(pollInterval: 10, usageCadence: 3_600, graceCap: 300))
        #expect(storage.values[SettingsStore.Key.lowBatteryMode] as? String == "onBattery")
        #expect(threads.afterAgentsStop == 900 && threads.unknownRetry == 1_800 && threads.batteryThreshold == 5)
        #expect(threads.lowBatteryMode == .onBattery && threads.lowBatteryGraceCap == 300)
        #expect(codex.cadence == 900 && claude.cadence == 900)
    }

    @Test("Invalid or unexpected stored values fall back to defaults; cadence is never faster than 5 min")
    func invalidValuesFallBack() {
        let storage = MemoryStorage()
        storage.values = [
            SettingsStore.Key.pollInterval: 0.1,
            SettingsStore.Key.afterAgentsStop: "five",
            SettingsStore.Key.unknownRetry: -1.0,
            SettingsStore.Key.batteryThreshold: 99,
            SettingsStore.Key.usageCadence: 60.0,
            SettingsStore.Key.lowBatteryMode: "below25",
            SettingsStore.Key.lowBatteryPollInterval: 2.0,
            SettingsStore.Key.lowBatteryUsageCadence: 600.0,
            SettingsStore.Key.lowBatteryGraceCap: 30.0,
        ]
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.pollInterval == 10)
        #expect(settings.afterAgentsStop == 300)
        #expect(settings.unknownRetry == 600)
        #expect(settings.batteryThreshold == 20)
        #expect(settings.usageCadence == 300)
        #expect(settings.lowBatteryMode == .below(30))
        #expect(settings.lowBatteryCustom == LowBatteryCustom.defaults)
    }

    @Test("A valid legacy waiting grace migrates once into afterAgentsStop and the legacy key stays")
    func waitingGraceMigration() {
        func load(_ values: [String: Any]) -> (SettingsStore, MemoryStorage) {
            let storage = MemoryStorage.upgraded()
            storage.values = values
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            return (SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude), storage)
        }
        let legacy = SettingsStore.Key.waitingGrace
        let key = SettingsStore.Key.afterAgentsStop

        let (migrated, migratedStorage) = load([legacy: 900.0])
        #expect(migrated.afterAgentsStop == 900)
        #expect(migratedStorage.values[key] as? Double == 900)
        #expect(migratedStorage.values[legacy] as? Double == 900)

        let (invalidLegacy, invalidStorage) = load([legacy: 42.0])
        #expect(invalidLegacy.afterAgentsStop == 300)
        #expect(invalidStorage.values[key] == nil)
        #expect(invalidStorage.values[legacy] as? Double == 42)

        let (newWins, newStorage) = load([legacy: 900.0, key: 60.0])
        #expect(newWins.afterAgentsStop == 60)
        #expect(newStorage.values[key] as? Double == 60)
        #expect(newStorage.values[legacy] as? Double == 900)

        let (repaired, repairedStorage) = load([legacy: 1_800.0, key: 7.0])
        #expect(repaired.afterAgentsStop == 1_800)
        #expect(repairedStorage.values[key] as? Double == 1_800)
        #expect(repairedStorage.values[legacy] as? Double == 1_800)

        let (neither, neitherStorage) = load([legacy: "x", key: "y"])
        #expect(neither.afterAgentsStop == 300)
        #expect(neitherStorage.values[key] as? String == "y")
    }

    @Test("The keep-awake hold is never persisted")
    func holdNotPersisted() {
        let storage = MemoryStorage.upgraded()
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        threads.hold = .untilDismissed
        threads.hold = .until(Date().addingTimeInterval(3_600))
        settings.batteryThreshold = 10
        #expect(Set(storage.values.keys).subtracting(accountDefaultsMigrationKeys) == ["pollInterval", SettingsStore.Key.batteryThreshold])
        let (fresh, _, _) = stores()
        _ = SettingsStore(storage: storage, threadStore: fresh, codexStore: codex, claudeStore: claude)
        #expect(fresh.hold == .automatic)
    }

    @Test("Second Claude account: off by default, a saved folder loads, nothing else written on load")
    func claude2Defaults() {
        let storage = MemoryStorage.upgraded()
        storage.values[SettingsStore.Key.claude2ConfigDirectory] = "~/.claude-work"
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let second = ClaudeUsageStore(account: .claude2, clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.timedOut })
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude, claude2Store: second, userHome: home)
        #expect(!settings.claude2Enabled && !second.isEnabled)
        #expect(settings.claude2Folder == "~/.claude-work")
        #expect(settings.claude2FolderURL?.path == "/Users/tester/.claude-work")
        #expect(second.configDirectory?.path == "/Users/tester/.claude-work")
        #expect(Set(storage.writes).isSubset(of: accountDefaultsMigrationKeys))

        // An invalid stored folder loads as none chosen, still without a write.
        let invalid = MemoryStorage.upgraded()
        invalid.values = [SettingsStore.Key.claude2ConfigDirectory: "~/.claude", SettingsStore.Key.claude2Enabled: "yes"]
        let loaded = SettingsStore(storage: invalid, threadStore: threads, codexStore: codex, claudeStore: claude, userHome: home)
        #expect(loaded.claude2Folder == nil && loaded.claude2FolderURL == nil && !loaded.claude2Enabled)
        #expect(Set(invalid.writes).isSubset(of: accountDefaultsMigrationKeys))
    }

    @Test("Folder rules: inside home, never ~/.claude or other tools' folders; edits write only on commit")
    func claude2FolderRules() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        func check(_ text: String) -> Result<String, Claude2Folder.Problem> {
            do { return .success(try Claude2Folder.validate(text, userHome: home).url.path) }
            catch { return .failure(error as! Claude2Folder.Problem) }
        }
        #expect(check("~/.claude-alt") == .success("/Users/tester/.claude-alt"))
        #expect(check(" /Users/tester/.claude-alt/ ") == .success("/Users/tester/.claude-alt"))
        #expect(check("~/work/../.claude-work") == .success("/Users/tester/.claude-work"))
        #expect(check("") == .failure(.empty))
        #expect(check("~") == .failure(.outsideHome))
        #expect(check("/tmp/claude") == .failure(.outsideHome))
        #expect(check(".claude-alt") == .failure(.outsideHome))
        #expect(check("/Users/testerX/.claude-alt") == .failure(.outsideHome))
        #expect(check("~/.claude") == .failure(.firstAccountFolder))
        #expect(check("~/.claude/alt") == .failure(.firstAccountFolder))
        #expect(check("~/.claude.json") == .failure(.reserved))
        #expect(check("~/.t3") == .failure(.reserved))
        #expect(check("~/.codex-secondary") == .failure(.reserved))
        // Case-insensitive volumes: a different spelling is the same folder.
        #expect(check("~/.Claude") == .failure(.firstAccountFolder))
        #expect(check("~/.CLAUDE.json") == .failure(.reserved))
        #expect(check("~/.T3") == .failure(.reserved))
        #expect(check("~/.Codex") == .failure(.reserved))

        let storage = MemoryStorage.upgraded()
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let second = ClaudeUsageStore(account: .claude2, clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.timedOut })
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude, claude2Store: second, userHome: home)
        #expect(settings.setClaude2Folder("/tmp/x") == .outsideHome)
        #expect(Set(storage.writes).isSubset(of: accountDefaultsMigrationKeys) && settings.claude2Folder == "~/.claude-alt")
        #expect(settings.setClaude2Folder("/Users/tester/.claude-work/") == nil)
        #expect(settings.claude2Folder == "~/.claude-work")
        #expect(storage.values[SettingsStore.Key.claude2ConfigDirectory] as? String == "~/.claude-work")
        #expect(second.configDirectory?.path == "/Users/tester/.claude-work")
        let reloaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude, userHome: home)
        #expect(reloaded.claude2Folder == "~/.claude-work")
    }

    @Test("Turning the second account on starts its probe; off stops and clears it; cadence reaches it")
    func claude2Toggle() async {
        let storage = MemoryStorage.upgraded()
        let log = CallLog()
        let (threads, codex, claude) = stores(log: log)
        defer { threads.stop() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-claude2-\(UUID())", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let configFolder = ClaudeConfigFolder()
        let second = ClaudeUsageStore(
            account: .claude2, configFolder: configFolder, clock: { ContinuousClock().now },
            probe: {
                log.record("claude2")
                return ClaudeUsageReading(
                    fiveHour: .notReported, weekly: .notReported, modelScoped: [], legacyModels: [:],
                    account: ClaudeAccountInfo(email: "b@example.test"), subscriptionType: "max",
                    receivedAt: Date(), claudeVersion: "2.1.278")
            },
            setupCheck: { .init(configExists: configFolder.url.map(UsageSetupCheck.directoryExists) ?? false) }
        )
        defer { second.stop() }
        let settings = SettingsStore(
            storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude, claude2Store: second,
            userHome: folder.deletingLastPathComponent()
        )
        settings.usageCadence = 600
        #expect(second.cadence == 600)
        second.start(scheduleTimer: false); await settle()
        #expect(log.count("claude2") == 0)
        #expect(settings.setClaude2Folder(folder.path) == nil)

        settings.claude2Enabled = true; await settle()
        #expect(storage.values[SettingsStore.Key.claude2Enabled] as? Bool == true)
        #expect(log.count("claude2") == 1 && second.row.snapshot != nil)
        #expect(UsageRefresh.isRefreshing(codex: codex, claude: [claude, second]) == false)

        settings.claude2Enabled = false
        #expect(storage.values[SettingsStore.Key.claude2Enabled] as? Bool == false)
        #expect(second.row.snapshot == nil && second.availability == .notSetUp)
        #expect(!second.refresh())
        #expect(log.count("claude2") == 1)
    }

    @Test("First enable ticks claude2 5-hour once; an existing claude2 limit is kept; off keeps them")
    func claude2AutoTick() {
        let storage = MemoryStorage.upgraded()
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let second = ClaudeUsageStore(account: .claude2, clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.timedOut })
        defer { second.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude, claude2Store: second)
        #expect(settings.menuBarLimits == MenuBarLimit.defaultSelection)
        settings.claude2Enabled = true
        let fiveHour = MenuBarLimit(.claude2, .window(.fiveHour))
        #expect(settings.menuBarLimits == MenuBarLimit.defaultSelection.merging([fiveHour: nil]) { a, _ in a })
        #expect((storage.values[SettingsStore.Key.menuBarLimits] as? [String: String])?["claude2:fiveHour"] == "default")
        settings.claude2Enabled = false
        #expect(settings.menuBarLimits.keys.contains(fiveHour))

        settings.toggle(fiveHour)
        let weekly = MenuBarLimit(.claude2, .window(.weekly))
        settings.toggle(weekly)
        settings.claude2Enabled = true
        #expect(settings.menuBarLimits.keys.contains(weekly) && !settings.menuBarLimits.keys.contains(fiveHour))
    }

    @Test("Enabling Devin with no saved Devin limit adds devin:weekly and preserves saved limits")
    func devinAutoTick() {
        let storage = MemoryStorage.upgraded()
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let devin = DevinUsageStore(read: { _ in .notSetUp })
        defer { devin.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude, devinStore: devin)
        #expect(!settings.devinEnabled && settings.menuBarLimits == MenuBarLimit.defaultSelection)
        settings.devinEnabled = true
        let weekly = MenuBarLimit(.devin, .window(.weekly))
        #expect(settings.menuBarLimits == MenuBarLimit.defaultSelection.merging([weekly: nil]) { a, _ in a })
        #expect((storage.values[SettingsStore.Key.menuBarLimits] as? [String: String])?["devin:weekly"] == "default")
        #expect(devin.isEnabled && storage.values[SettingsStore.Key.devinEnabled] as? Bool == true)
        settings.devinEnabled = false
        #expect(settings.menuBarLimits.keys.contains(weekly) && !devin.isEnabled)

        // A saved Devin limit, even Highest used, is kept as it is.
        settings.toggle(weekly)
        let highest = MenuBarLimit(.devin, .highest)
        settings.toggle(highest)
        settings.devinEnabled = true
        #expect(settings.menuBarLimits.keys.filter { $0.account == .devin } == [highest])
        #expect(MenuBarLimit.defaultSelection.keys.allSatisfy(settings.menuBarLimits.keys.contains))
    }

    @Test("Account badges: absent is Default, invalid entries fall back, Default removes the key")
    func accountBadges() {
        let storage = MemoryStorage()
        storage.values[SettingsStore.Key.menuBarAccountBadges] = [
            "codex": "text:W", "codex2": "symbol:star.fill", "claude": "text:toolong", "claude2": "symbol:no.such.symbol",
            "nobody": "none", "codex3": 7,
        ] as [String: Any]
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.menuBarAccountBadges == [.codex: .text("W"), .codex2: .symbol("star.fill")])
        #expect(Set(storage.writes).isSubset(of: accountDefaultsMigrationKeys))
        #expect(settings.menuBarPreferences.badges == settings.menuBarAccountBadges)

        settings.setBadge(.text(" a-b c "), for: .claude)
        #expect(settings.menuBarAccountBadges[.claude] == .text("ab"))
        settings.setBadge(.text("  "), for: .claude2)
        settings.setBadge(.symbol("no.such.symbol"), for: .claude2)
        #expect(settings.menuBarAccountBadges[.claude2] == nil)
        settings.setBadge(.symbol("trash"), for: .claude2)
        #expect(settings.menuBarAccountBadges[.claude2] == .symbol("trash"))
        settings.setBadge(.none, for: .claude2)
        #expect(storage.values[SettingsStore.Key.menuBarAccountBadges] as? [String: String]
            == ["codex": "text:W", "codex2": "symbol:star.fill", "claude": "text:ab", "claude2": "none"])
        for account in AccountRef.allCases { settings.setBadge(.default, for: account) }
        #expect(storage.values[SettingsStore.Key.menuBarAccountBadges] == nil)
        #expect(storage.writes.last == SettingsStore.Key.menuBarAccountBadges)

        let fresh = MemoryStorage.upgraded()
        let defaults = SettingsStore(storage: fresh, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(defaults.menuBarAccountBadges.isEmpty && Set(fresh.writes).isSubset(of: accountDefaultsMigrationKeys))
        #expect(MenuBarAccountBadge(storageValue: "text:é1") == .text("é1"))
        #expect(MenuBarAccountBadge(storageValue: "text:") == .default)
        #expect(MenuBarAccountBadge(storageValue: nil) == .default)
        #expect(MenuBarAccountBadge(storageValue: "symbol:trash") == .symbol("trash"))
        #expect(MenuBarAccountBadge(storageValue: "symbol:Trash") == .default)
        #expect(MenuBarAccountBadge(storageValue: "symbol:") == .default)
    }

    @Test("Notification settings: defaults, invalid threshold → 90, nothing written on load")
    func notificationSettings() {
        let storage = MemoryStorage.upgraded()
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.notificationPrefs == NotificationPrefs(
            needsYou: true, usageHigh: true, usageThreshold: 90, usageReset: true, holdEnding: true, resetExpiry: false))
        #expect(!settings.notifyHoldEndedAwake)
        #expect(settings.notifiedResetExpiries.isEmpty)
        #expect(Set(storage.writes).isSubset(of: accountDefaultsMigrationKeys))

        let invalid = MemoryStorage.upgraded()
        invalid.values = [
            SettingsStore.Key.notifyUsageThreshold: 75, SettingsStore.Key.notifyNeedsYou: "yes",
            SettingsStore.Key.notifiedResetExpiries: ["codex:1800000000", 7],
        ]
        let loaded = SettingsStore(storage: invalid, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(loaded.notifyUsageThreshold == 90 && loaded.notifyNeedsYou)
        #expect(loaded.notifiedResetExpiries == ["codex:1800000000"])
        #expect(Set(invalid.writes).isSubset(of: accountDefaultsMigrationKeys))

        settings.notifyUsageThreshold = 50
        settings.notifyResetExpiry = true
        settings.notifyNeedsYou = false
        settings.notifyHoldEndedAwake = true
        settings.notifiedResetExpiries = ["codex2:1800000000"]
        let reloaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(reloaded.notificationPrefs == NotificationPrefs(
            needsYou: false, usageHigh: true, usageThreshold: 50, usageReset: true, holdEnding: true, resetExpiry: true,
            holdEndedAwake: true))
        #expect(reloaded.notifiedResetExpiries == ["codex2:1800000000"])
        settings.notifiedResetExpiries = []
        #expect(storage.values[SettingsStore.Key.notifiedResetExpiries] == nil)
    }

    private func node(_ nodes: [MenuNode], _ path: String...) -> MenuNode? {
        var current = nodes
        var found: MenuNode?
        for title in path {
            found = current.first { $0.title == title }
            current = found?.children ?? []
        }
        return found
    }

    // E5's removed AppKit settings-menu path is retired, not verified by this store test.
    @Test("Poll setting persists and reloads 10 s in a disposable defaults domain")
    func pollSettingPersistence() throws {
        let suite = DisposableDefaults.suite("test")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { DisposableDefaults.remove(suite) }
        defaults.set(5.0, forKey: SettingsStore.Key.pollInterval)
        defaults.set(10, forKey: SettingsStore.Key.batteryThreshold)
        defaults.set("preserve", forKey: "unrelated")
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: defaults, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.pollInterval == 5)
        settings.pollInterval = 10
        #expect(settings.pollInterval == 10 && threads.pollInterval == 10)
        let freshDefaults = try #require(UserDefaults(suiteName: suite))
        #expect(freshDefaults.double(forKey: SettingsStore.Key.pollInterval) == 10)
        let (freshThreads, freshCodex, freshClaude) = stores()
        let reloaded = SettingsStore(storage: freshDefaults, threadStore: freshThreads, codexStore: freshCodex, claudeStore: freshClaude)
        #expect(reloaded.pollInterval == 10)
        #expect(reloaded.batteryThreshold == 10)
        #expect(freshDefaults.string(forKey: "unrelated") == "preserve")
    }

    @Test("Settings writes preserve the cutoff, unrelated values and existing control behavior")
    func configurationWrites() {
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let storage = MemoryStorage()
        storage.values = ["batteryThreshold": 10, "unrelated": "preserve"]
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        settings.manualHoldsHonorCutoff = true
        #expect(threads.manualHoldsHonorCutoff)
        settings.closedLidProtection = true
        #expect(threads.closedLid.enabled)
        settings.closedLidProtection = false
        settings.lowBatteryMode = .onBattery
        settings.lowBatteryPollInterval = 60
        settings.lowBatteryUsageCadence = 3600
        settings.lowBatteryGraceCap = 300
        settings.restoreLowBatteryDetailDefaults()
        #expect(settings.lowBatteryMode == .onBattery && settings.lowBatteryCustom == LowBatteryCustom.defaults)
        #expect(settings.batteryThreshold == 10 && storage.values["unrelated"] as? String == "preserve")
        #expect(storage.values["manualHoldsHonorCutoff"] as? Bool == true)
        #expect(storage.values["closedLidProtection"] as? Bool == false)
    }

    @Test("Saved presets and model limits are no longer read and stay untouched")
    func removedSettingsKeepTheirKeys() {
        let storage = MemoryStorage()
        storage.values = ["timedHoldPresets": [120, 15, 15, 1], "claudeModelLimits": "hidden", "unrelated": "preserve"]
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        let menu = PanelMenus.statusItem(store: threads, settings: settings, canRefresh: true, refreshDisabledReason: nil,
                                         refresh: {}, openSettings: {}, custom: {}, quit: {})
        #expect(menu[0].children.prefix(5).map { $0.title ?? "—" }
            == ["Automatic", "Until I dismiss", "For 30 min", "For 60 min", "Custom…"])
        settings.pollInterval = 5
        settings.batteryThreshold = 10
        #expect(storage.values["timedHoldPresets"] as? [Int] == [120, 15, 15, 1])
        #expect(storage.values["claudeModelLimits"] as? String == "hidden")
        #expect(storage.values["unrelated"] as? String == "preserve")
    }

    @Test("Keep-awake menu presets: defaults, saved order, add, remove and the cap")
    func holdPresets() {
        let storage = MemoryStorage.upgraded()
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        func make() -> SettingsStore { SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude) }
        var settings = make()
        #expect(settings.holdPresets == [.timed(1_800), .timed(3_600)])
        #expect(storage.values["holdPresets"] == nil)

        settings.add(holdPreset: .untilClock(hour: 10, minute: 30))
        settings.add(holdPreset: .timed(900))
        settings.add(holdPreset: .timed(900))
        settings.add(holdPreset: .untilDismissed)
        settings.add(holdPreset: .untilClock(hour: 7, minute: 0))
        #expect(storage.values["holdPresets"] as? [String] == ["15", "30", "60", "7:00", "10:30"])
        let menu = PanelMenus.statusItem(store: threads, settings: settings, canRefresh: true, refreshDisabledReason: nil,
                                         refresh: {}, openSettings: {}, custom: {}, quit: {})
        #expect(menu[0].children.prefix(8).map { $0.title ?? "—" }
            == ["Automatic", "Until I dismiss", "For 15 min", "For 30 min", "For 60 min",
                RightNowHold.untilClock(hour: 7, minute: 0).label, RightNowHold.untilClock(hour: 10, minute: 30).label, "Custom…"])

        settings.remove(holdPreset: .timed(1_800))
        settings = make()
        #expect(settings.holdPresets == [.timed(900), .timed(3_600), .untilClock(hour: 7, minute: 0), .untilClock(hour: 10, minute: 30)])
        for minutes in 1...10 { settings.add(holdPreset: .timed(TimeInterval(minutes) * 60)) }
        #expect(settings.holdPresets.count == SettingsStore.maxHoldPresets)
        #expect(!settings.canAdd(holdPreset: .timed(7_200)))

        // Saved junk is dropped, duplicates collapse, and an emptied list stays empty.
        storage.values["holdPresets"] = ["120", "soon", 5, "25:00", "120", "8:15"]
        #expect(make().holdPresets == [.timed(7_200), .untilClock(hour: 8, minute: 15)])
        storage.values["holdPresets"] = [String]()
        #expect(make().holdPresets.isEmpty)
    }

    @Test("A saved hidden or full-bars model setting still shows bars; the key stays")
    func modelLimitsAlwaysBars() {
        for saved in ["hidden", "fullBars", "textOnly", "automatic"] {
            let storage = MemoryStorage.upgraded()
            storage.values = ["claudeModelLimits": saved]
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            let panel = PanelView(store: threads, usageStore: codex, claudeUsageStore: claude, settings: settings)
            #expect(panel.modelLimits == .automatic)
            #expect(storage.values["claudeModelLimits"] as? String == saved)
        }
    }

    @Test("The right-now menu sets the hold at selection time and has no stop-choice submenu")
    func rightNowMenuTree() {
        let (threads, _, _) = stores()
        defer { threads.stop() }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var clock = start
        var customs = 0
        func menu() -> [MenuNode] { PanelMenus.rightNow(store: threads,
            presets: [15, 30, 60, 120].map { .timed($0 * 60) }, custom: { customs += 1 }, now: { clock }) }

        #expect(menu().map { $0.title ?? "—" }
            == ["Automatic", "Until I dismiss", "For 15 min", "For 30 min", "For 60 min", "For 120 min", "Custom…", "—", "Your keep-awake keeps going on low battery"])
        #expect(menu().filter(\.isChecked).map(\.title) == ["Automatic"])

        clock = start.addingTimeInterval(120)
        node(menu(), "For 60 min")?.perform()
        #expect(threads.hold == .until(start.addingTimeInterval(120 + 3_600)))
        #expect(menu().filter(\.isChecked).isEmpty)
        let timedMenu = menu()
        clock = start.addingTimeInterval(240)
        node(timedMenu, "+15 min")?.perform()
        #expect(threads.hold == .until(start.addingTimeInterval(120 + 3600 + 900)))
        node(menu(), "Custom…")?.perform()
        #expect(customs == 1)
        threads.hold = .until(start)
        node(menu(), "+15 min")?.perform()
        #expect(threads.hold == .until(clock.addingTimeInterval(900)))
        node(menu(), "Return to Automatic")?.perform()
        node(timedMenu, "+15 min")?.perform()
        #expect(threads.hold == .automatic)
        node(menu(), "Until I dismiss")?.perform()
        #expect(threads.hold == .untilDismissed)
        node(menu(), "Automatic")?.perform()
        #expect(threads.hold == .automatic)
    }

    @Test("Restore Defaults resets only the three detail values and keeps the mode")
    func restoreDefaultsScope() {
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: MemoryStorage.upgraded(), threadStore: threads, codexStore: codex, claudeStore: claude)
        settings.pollInterval = 5
        settings.afterAgentsStop = 60
        settings.lowBatteryMode = .off
        settings.lowBatteryPollInterval = 60
        settings.lowBatteryGraceCap = 300
        settings.restoreLowBatteryDetailDefaults()
        #expect(settings.lowBatteryMode == .off)
        #expect(settings.lowBatteryCustom == LowBatteryCustom.defaults)
        #expect(settings.pollInterval == 5 && settings.afterAgentsStop == 60)
    }

    @Test("A name draft saves trimmed while the field keeps its text; empty resets")
    func nicknameDraft() throws {
        let storage = MemoryStorage.upgraded()
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        var draft = ""
        for character in " my work " {
            draft.append(character)
            settings.setNickname(draft, for: .codex)
        }
        #expect(draft == " my work " && settings.nicknames[.codex] == "my work")
        #expect(storage.values["accountNicknames"] as? [String: String] == ["codex": "my work"])
        settings.setNickname("", for: .codex)
        #expect(settings.nicknames[.codex] == nil && storage.values["accountNicknames"] == nil)
    }

    @Test("Nicknames persist per account, and Reset restores the default name and removes the key")
    func nicknamesPersistAndReset() {
        let storage = MemoryStorage.upgraded()
        let key = SettingsStore.Key.accountNicknames
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(settings.nicknames.isEmpty)
            #expect(AccountRef.allCases.map(settings.label) == ["Codex", "Codex 2", "Claude", "Claude 2", "Antigravity", "Devin"])
            settings.setNickname("  Personal ", for: .codex)
            settings.setNickname("Work", for: .codex2)
            #expect(storage.values[key] as? [String: String] == ["codex": "Personal", "codex2": "Work"])
            #expect(settings.label(for: .codex) == "Codex · Personal")
            #expect(settings.label(for: .codex2) == "Codex · Work")
            #expect(settings.label(for: .claude) == "Claude")
        }
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let reloaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(reloaded.nicknames == [.codex: "Personal", .codex2: "Work"])
        reloaded.setNickname(" \n", for: .codex)
        #expect(reloaded.label(for: .codex) == "Codex")
        #expect(storage.values[key] as? [String: String] == ["codex2": "Work"])
        reloaded.resetNickname(for: .codex2)
        #expect(reloaded.label(for: .codex2) == "Codex 2")
        #expect(storage.values[key] == nil)
        #expect(storage.values.keys.contains(key) == false)
    }

    @Test("Invalid stored nicknames fall back per entry without discarding valid ones")
    func invalidNicknames() {
        func load(_ value: Any) -> SettingsStore {
            let storage = MemoryStorage.upgraded()
            storage.values = [SettingsStore.Key.accountNicknames: value]
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            return SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        }
        #expect(load("Work").nicknames.isEmpty)
        #expect(load(["codex": "Work"] as [String: String]).nicknames == [.codex: "Work"])
        let mixed = load([
            "codex": "Personal",
            "codex2": 7,
            "claude": String(repeating: "x", count: 25),
            "codex3": "Other",
        ] as [String: Any])
        #expect(mixed.nicknames == [.codex: "Personal"])
        #expect(load(["codex": "", "codex2": " Work", "claude": "a\nb"] as [String: Any]).nicknames.isEmpty)
        #expect(load(["claude": "a\u{7}b", "codex2": "Work"] as [String: Any]).nicknames == [.codex2: "Work"])
    }

    @Test("A probe-reported email never becomes an account label")
    func probeEmailNeverShown() async {
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: MemoryStorage.upgraded(), threadStore: threads, codexStore: codex, claudeStore: claude)
        claude.start(scheduleTimer: false)
        await settle()
        #expect(claude.row.snapshot?.email == "a@example.test")
        #expect(settings.nicknames.isEmpty)
        #expect(AccountRef.allCases.allSatisfy { !settings.label(for: $0).contains("@") })
        claude.stop()
    }

    @Test("An expired timed hold resets to Automatic before the policy evaluates")
    func expiredTimedHoldResets() {
        let (threads, _, _) = stores()
        defer { threads.stop() }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        threads.hold = .until(start.addingTimeInterval(3_600))
        threads.evaluateKeepAwake(now: start.addingTimeInterval(3_599))
        #expect(threads.hold == .until(start.addingTimeInterval(3_600)))
        #expect(threads.keepAwakeDecision.reason == .timed(until: start.addingTimeInterval(3_600)))
        threads.evaluateKeepAwake(now: start.addingTimeInterval(3_600))
        #expect(threads.hold == .automatic)
        #expect(threads.keepAwakeDecision.reason == .unknownRetry(until: start.addingTimeInterval(4_199)))
    }

    @Test("Cutoff pauses a timed deadline; expiry returns Automatic while work still holds")
    func timedHoldCutoffAndWorkingExpiry() {
        let battery = BatteryBox()
        battery.reading = BatteryReading(percent: 9, isOnBatteryPower: true)
        let (threads, codex, claude) = stores(battery: battery)
        defer { threads.stop() }
        let storage = MemoryStorage()
        storage.values["batteryThreshold"] = 10
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        settings.manualHoldsHonorCutoff = true
        threads.batteryMonitor.refresh()
        let now = Date()
        let until = now.addingTimeInterval(60)
        threads.hold = .until(until)
        threads.evaluateKeepAwake(now: now)
        #expect(threads.hold == .until(until))
        #expect(threads.keepAwakeDecision.release == .holdPausedByCutoff(percent: 9))
        battery.reading = BatteryReading(percent: 50, isOnBatteryPower: true)
        threads.batteryMonitor.refresh()
        let working = ThreadSummary(threadId: "fixture-work", title: "Fixture", projectId: nil,
            projectTitle: nil, updatedAt: nil, snoozedUntil: nil, isMuted: false,
            pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: true, runningSince: now, hasUnknownTurnState: false,
            state: .working, observedStateSince: now, runtimeStatus: "running")
        threads.seedForPreview(threads: [working], health: .ok(at: until), now: until)
        #expect(threads.hold == .automatic && threads.keepAwakeDecision.reason == .working(count: 1))
        #expect(settings.batteryThreshold == 10)
    }

    @Test("Effective cadences follow init, normal, Custom and mode edits and low battery flips")
    func effectiveCadenceWiring() {
        let battery = BatteryBox()
        battery.reading = BatteryReading(percent: 25, isOnBatteryPower: true)
        let (threads, codex, claude) = stores(battery: battery)
        defer { threads.stop() }
        threads.batteryMonitor.refresh()
        threads.pollInterval = 2
        var pollWrites: [TimeInterval] = []
        let subscription = threads.$pollInterval.dropFirst().sink { pollWrites.append($0) }
        defer { subscription.cancel() }

        // Initialization: Below 30% is active at 25% on battery.
        let settings = SettingsStore(storage: MemoryStorage.upgraded(), threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(threads.lowBatteryActive)
        #expect(threads.pollInterval == 30)
        #expect(codex.cadence == 900 && claude.cadence == 900)
        #expect(threads.keepAwakeSettings.graceCap == 60)

        // Normal edit slower than Custom wins; a faster one does not speed things up.
        settings.pollInterval = 5
        #expect(threads.pollInterval == 30)
        settings.usageCadence = 1_800
        #expect(codex.cadence == 1_800 && claude.cadence == 1_800)
        settings.usageCadence = 300

        // Custom edits.
        settings.lowBatteryPollInterval = 60
        #expect(threads.pollInterval == 60)
        settings.lowBatteryUsageCadence = 3_600
        #expect(codex.cadence == 3_600 && claude.cadence == 3_600)

        // Mode edit to Off restores the normal values.
        settings.lowBatteryMode = .off
        #expect(!threads.lowBatteryActive)
        #expect(threads.pollInterval == 5)
        #expect(codex.cadence == 300 && claude.cadence == 300)
        #expect(threads.keepAwakeSettings.graceCap == nil)

        // Active-state flips from the battery reading.
        settings.lowBatteryMode = .onBattery
        #expect(threads.pollInterval == 60)
        battery.reading = BatteryReading(percent: 25, isOnBatteryPower: false)
        threads.batteryMonitor.refresh()
        threads.evaluateKeepAwake()
        #expect(!threads.lowBatteryActive)
        #expect(threads.pollInterval == 5)
        #expect(codex.cadence == 300 && claude.cadence == 300)
        battery.reading = BatteryReading(percent: 80, isOnBatteryPower: true)
        threads.batteryMonitor.refresh()
        threads.evaluateKeepAwake()
        #expect(threads.lowBatteryActive)
        #expect(threads.pollInterval == 60)

        // An unchanged effective value causes no write.
        let before = pollWrites.count
        settings.pollInterval = 10
        threads.evaluateKeepAwake()
        settings.lowBatteryUsageCadence = 1_800
        #expect(pollWrites.count == before)
        #expect(pollWrites == [30, 60, 5, 60, 5, 60])

        // Restore Defaults keeps the mode.
        settings.restoreLowBatteryDetailDefaults()
        #expect(settings.lowBatteryMode == .onBattery)
        #expect(settings.lowBatteryCustom == LowBatteryCustom.defaults)
        #expect(threads.lowBatteryActive)
        #expect(threads.pollInterval == 30)
        #expect(codex.cadence == 900 && claude.cadence == 900)
    }

    @Test("Unified refresh fans out once per account and honors single-flight and the 15 s cooldown")
    func unifiedRefreshCooldown() async {
        let clock = StepClock()
        let log = CallLog()
        let (_, codex, claude) = stores(clock: clock, log: log)
        codex.start(scheduleTimer: false)
        claude.start(scheduleTimer: false)
        #expect(UsageRefresh.isRefreshing(codex: codex, claude: claude))
        #expect(UsageRefresh.disabledReason(codex: codex, claude: claude) == "Refreshing")
        #expect(UsageRefresh.userInitiated(codex: codex, claude: claude) == false)
        await settle()
        #expect(!UsageRefresh.canRefresh(codex: codex, claude: claude))
        #expect(UsageRefresh.userInitiated(codex: codex, claude: claude) == false)
        #expect(UsageRefresh.disabledReason(codex: codex, claude: claude) == "Ready in 15s")
        #expect(log.count("codex") == 1 && log.count("codex2") == 1 && log.count("claude") == 1)
        clock.advance(14)
        #expect(!UsageRefresh.userInitiated(codex: codex, claude: claude))
        #expect(UsageRefresh.disabledReason(codex: codex, claude: claude) == "Ready in 1s")
        clock.advance(1)
        #expect(UsageRefresh.canRefresh(codex: codex, claude: claude))
        #expect(UsageRefresh.disabledReason(codex: codex, claude: claude) == nil)
        #expect(UsageRefresh.userInitiated(codex: codex, claude: claude))
        #expect(UsageRefresh.userInitiated(codex: codex, claude: claude) == false)
        await settle()
        #expect(log.count("codex") == 2 && log.count("codex2") == 2 && log.count("claude") == 2)
        codex.stop()
        claude.stop()
    }

    @Test("Unified refresh skips a paused Claude row but still refreshes Codex")
    func unifiedRefreshSkipsPausedClaude() async {
        let clock = StepClock()
        let log = CallLog()
        let (_, codex, claude) = stores(clock: clock, log: log, claudeFailure: .unexpectedActivity)
        codex.start(scheduleTimer: false)
        claude.start(scheduleTimer: false)
        await settle()
        #expect(claude.isPausedAfterActivity)
        clock.advance(15)
        #expect(UsageRefresh.userInitiated(codex: codex, claude: claude))
        await settle()
        #expect(log.count("codex") == 2 && log.count("claude") == 1)
        #expect(claude.isPausedAfterActivity)
        let absentCodex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: Date.init, probe: { _ in throw CodexUsageError.cancelled }, homeCheck: { _ in false })
        absentCodex.start(scheduleTimer: false)
        #expect(UsageRefresh.disabledReason(codex: absentCodex, claude: claude) == "Claude paused — use Retry Claude")
        #expect(!UsageRefresh.userInitiated(codex: absentCodex, claude: claude))
        absentCodex.stop()
        codex.stop()
        claude.stop()
    }

    @Test("Slow probes keep refreshing feedback visible and reject another request without launching")
    func slowRefreshFeedback() async {
        let gate = RefreshGate()
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: Date.init, probe: { _ in
            await gate.wait()
            throw CodexUsageError.cancelled
        }, homeCheck: { _ in true })
        let claude = ClaudeUsageStore(clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.cancelled },
            setupCheck: { .init(configExists: false, executableExists: false) })
        codex.start(scheduleTimer: false)
        claude.start(scheduleTimer: false)
        // State is published before either asynchronous probe completes.
        #expect(UsageRefresh.disabledReason(codex: codex, claude: claude) == "Refreshing")
        for _ in 0..<100 where await gate.count < 2 { await Task.yield() }
        #expect(await gate.count == 2)
        #expect(!UsageRefresh.userInitiated(codex: codex, claude: claude))
        #expect(await gate.count == 2)
        await gate.finish()
        await settle()
        codex.stop()
        claude.stop()
    }

    // MARK: 1.0d menu bar readout keys

    @Test("Menu bar readout defaults when nothing is stored, without writing any key")
    func menuBarDefaults() {
        let storage = MemoryStorage.upgraded()
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.menuBarHideFullLimits == false)
        #expect(settings.menuBarMode == .both)
        #expect(settings.menuBarLimits == MenuBarLimit.defaultSelection)
        #expect(settings.menuBarShowUsage == .always)
        #expect(settings.menuBarLabels == .marksAndTags)
        #expect(settings.menuBarWaitingCount == .whenTwoOrMore)
        #expect(settings.menuBarPreferences == MenuBarPreferences())
        for key in ["menuBarMode", "menuBarUsageItems", "menuBarLimits", "menuBarShowUsage", "menuBarLabels", "menuBarWaitingCount"] {
            #expect(storage.values[key] == nil)
        }
    }

    @Test("Hide full limits persists")
    func hideFullLimitsRoundTrip() {
        let storage = MemoryStorage.upgraded()
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(!settings.menuBarHideFullLimits)
        settings.menuBarHideFullLimits = true
        #expect(SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude).menuBarHideFullLimits)
    }

    @Test("Every readout option round-trips through reconstructed stores")
    func menuBarRoundTrip() {
        for mode in MenuBarMode.allCases {
            for show in MenuBarShowUsage.allCases {
                for labels in MenuBarLabelStyle.allCases {
                    for count in MenuBarWaitingCount.allCases {
                        let storage = MemoryStorage.upgraded()
                        do {
                            let (threads, codex, claude) = stores()
                            defer { threads.stop() }
                            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
                            settings.menuBarMode = mode
                            settings.menuBarShowUsage = show
                            settings.menuBarLabels = labels
                            settings.menuBarWaitingCount = count
                        }
                        let (threads, codex, claude) = stores()
                        defer { threads.stop() }
                        let reloaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
                        #expect(reloaded.menuBarMode == mode && reloaded.menuBarShowUsage == show)
                        #expect(reloaded.menuBarLabels == labels && reloaded.menuBarWaitingCount == count)
                    }
                }
            }
        }
        let opus = MenuBarLimit(.claude, .window(.model("opus 4")))
        for rule in [nil] + MenuBarShowUsage.allCases.map(Optional.some) {
            let storage = MemoryStorage.upgraded()
            do {
                let (threads, codex, claude) = stores()
                defer { threads.stop() }
                let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
                settings.menuBarLimits = [:]
                settings.toggle(opus)
                settings.setRule(rule, for: opus)
            }
            #expect(storage.values["menuBarLimits"] as? [String: String] == ["claude:model:opus 4": rule?.rawValue ?? "default"])
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let reloaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(reloaded.menuBarLimits == [opus: rule])
        }
    }

    @Test("Stored stable raw values are exactly the documented strings")
    func menuBarRawValues() {
        #expect(MenuBarMode.allCases.map(\.rawValue) == ["statusOnly", "usage", "statusAndUsage"])
        #expect(MenuBarShowUsage.allCases.map(\.rawValue) == ["always", "atLeast50", "atLeast75", "atLeast90", "staleOrFailing"])
        #expect(MenuBarLabelStyle.allCases.map(\.rawValue) == ["marksAndTags", "plainText"])
        #expect(MenuBarWaitingCount.allCases.map(\.rawValue) == ["off", "whenTwoOrMore"])
        #expect(MenuBarCodexMarker.allCases.map(\.rawValue) == ["subscript", "badge"])
        #expect(MenuBarMode.allCases.map(\.label) == ["Agent status", "Usage limits", "Both"])
        #expect(MenuBarLabelStyle.allCases.map(\.label) == ["Logos", "Text"])
        #expect(MenuBarCodexMarker.allCases.map(\.label) == ["Below logo", "In corner"])
        #expect(MenuBarShowUsage.allCases.map(\.label) == ["Always", "At 50% or more", "At 75% or more", "At 90% or more", "Only when out of date or failing"])
    }

    @Test("Corrupt readout values fall back; empty and duplicate selections normalize")
    func menuBarValidation() {
        func load(_ values: [String: Any]) -> SettingsStore {
            let storage = MemoryStorage.upgraded()
            storage.values = values
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            return SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        }
        let corrupt = load([
            "menuBarMode": "usageOnly", "menuBarShowUsage": 75, "menuBarLabels": true,
            "menuBarWaitingCount": "always", "menuBarUsageItems": "tightestCodex",
        ])
        #expect(corrupt.menuBarPreferences == MenuBarPreferences())
        #expect(load(["menuBarUsageItems": ["tightestCodex", "bogus"]]).menuBarLimits == MenuBarLimit.defaultSelection)
        #expect(load(["menuBarUsageItems": [1, 2]]).menuBarLimits == MenuBarLimit.defaultSelection)
        #expect(load(["menuBarUsageItems": [String]()]).menuBarLimits.isEmpty)
        let codexWeekly = MenuBarLimit(.codex, .window(.weekly)), claudeWeekly = MenuBarLimit(.claude, .window(.weekly))
        let duplicated = load(["menuBarUsageItems": ["claudeWeekly", "codexWeekly", "claudeWeekly"]])
        #expect(duplicated.menuBarLimits == [claudeWeekly: nil, codexWeekly: nil])
        duplicated.setRule(.atLeast75, for: claudeWeekly)
        duplicated.toggle(claudeWeekly)
        #expect(duplicated.menuBarLimits == [codexWeekly: nil])
        duplicated.toggle(claudeWeekly)
        #expect(duplicated.menuBarLimits == [codexWeekly: nil, claudeWeekly: nil])
        duplicated.setRule(.atLeast90, for: MenuBarLimit(.codex2, .highest))
        #expect(duplicated.menuBarLimits.count == 2)
    }

    @Test("Writing readout keys leaves cadence, hold and nicknames untouched")
    func menuBarIsolation() {
        let storage = MemoryStorage()
        storage.values = ["pollInterval": 5.0, "claudeModelLimits": "automatic", "accountNicknames": ["codex2": "Work"]]
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        let before = storage.values.keys.sorted()
        threads.hold = .untilDismissed
        settings.menuBarMode = .both
        settings.menuBarLimits = [:]
        settings.menuBarShowUsage = .always
        settings.menuBarLabels = .plainText
        settings.menuBarWaitingCount = .off
        #expect(storage.values["pollInterval"] as? Double == 5)
        #expect(storage.values["claudeModelLimits"] as? String == "automatic")
        #expect(storage.values["accountNicknames"] as? [String: String] == ["codex2": "Work"])
        #expect(settings.nicknames == [.codex2: "Work"])
        #expect(threads.pollInterval == 5 && codex.cadence == 300)
        #expect(threads.hold == .untilDismissed)
        let added = Set(storage.values.keys).subtracting(before)
        #expect(added == ["menuBarMode", "menuBarLimits", "menuBarShowUsage", "menuBarLabels", "menuBarWaitingCount"])
        #expect(storage.values["menuBarLimits"] as? [String: String] == [:])
    }
}

// MARK: - Closed-lid plan Phase 2 settings (CL1, CL2)

extension SettingsStoreTests {
    @Test("Closed-lid opt-in and manual cutoff preference default off when absent, without writing keys")
    func closedLidDefaults() {
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let storage = MemoryStorage.upgraded()
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.closedLidProtection == false)
        #expect(settings.sleepOnLidClosedRelease && threads.releaseSleepEnabled)
        #expect(settings.manualHoldsHonorCutoff == false)
        #expect(threads.manualHoldsHonorCutoff == false)
        #expect(threads.keepAwakeSettings.manualHoldsHonorCutoff == false)
        #expect(Set(storage.values.keys).subtracting(accountDefaultsMigrationKeys) == ["pollInterval"])
    }

    @Test("A saved 10% cutoff and other choices load unchanged alongside the new keys")
    func savedChoicesSurviveNewKeys() {
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let storage = MemoryStorage()
        storage.values = [
            "batteryThreshold": 10, "afterAgentsStop": 900.0, "pollInterval": 5.0,
            "accountNicknames": ["codex": "Work"], "menuBarMode": "statusAndUsage",
        ]
        let before = storage.values.count
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.batteryThreshold == 10 && threads.batteryThreshold == 10)
        #expect(settings.afterAgentsStop == 900 && settings.pollInterval == 5)
        #expect(settings.label(for: .codex) == "Codex · Work")
        #expect(settings.menuBarMode == .both)
        #expect(settings.closedLidProtection == false && settings.manualHoldsHonorCutoff == false)
        #expect(storage.values.keys.filter { !accountDefaultsMigrationKeys.contains($0) }.count == before)
    }

    @Test("Both preferences round-trip, reach the thread store, and invalid values fall back off")
    func closedLidRoundTrip() {
        let storage = MemoryStorage.upgraded()
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            settings.manualHoldsHonorCutoff = true
            settings.closedLidProtection = true
            settings.sleepOnLidClosedRelease = false
            #expect(!threads.releaseSleepEnabled)
            #expect(storage.values["sleepOnLidClosedRelease"] as? Bool == false)
            #expect(threads.manualHoldsHonorCutoff)
            #expect(storage.values["manualHoldsHonorCutoff"] as? Bool == true)
            #expect(storage.values["closedLidProtection"] as? Bool == true)
            // The transient hold is still never persisted.
            threads.hold = .untilDismissed
            #expect(storage.values.keys.allSatisfy { !$0.lowercased().contains("hold") || $0 == "manualHoldsHonorCutoff" })
        }
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(settings.manualHoldsHonorCutoff && settings.closedLidProtection)
            #expect(!settings.sleepOnLidClosedRelease && !threads.releaseSleepEnabled)
            #expect(threads.keepAwakeSettings.manualHoldsHonorCutoff)
            #expect(threads.hold == .automatic)
        }
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            storage.values["manualHoldsHonorCutoff"] = "yes"
            storage.values["closedLidProtection"] = 7
            storage.values["sleepOnLidClosedRelease"] = "no"
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(settings.manualHoldsHonorCutoff == false && settings.closedLidProtection == false)
            #expect(settings.sleepOnLidClosedRelease)
        }
    }

    @Test("After-work sleep defaults off, round-trips and reaches the thread store")
    func afterWorkSleepSetting() {
        let storage = MemoryStorage.upgraded()
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(!settings.sleepWhenAgentsFinish && !threads.afterWorkSleepEnabled)
            #expect(storage.values["sleepWhenAgentsFinish"] == nil)
            settings.sleepWhenAgentsFinish = true
            #expect(storage.values["sleepWhenAgentsFinish"] as? Bool == true && threads.afterWorkSleepEnabled)
        }
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(settings.sleepWhenAgentsFinish && threads.afterWorkSleepEnabled)
        }
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            storage.values["sleepWhenAgentsFinish"] = "yes"
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(!settings.sleepWhenAgentsFinish && !threads.afterWorkSleepEnabled)
        }
    }

    @Test("Hold-end sleep (PS1a) defaults off, round-trips and reaches the thread store")
    func holdEndSleepSetting() {
        let storage = MemoryStorage.upgraded()
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(!settings.sleepWhenHoldEnds && !threads.holdEndSleepEnabled)
            #expect(storage.values["sleepWhenHoldEnds"] == nil)
            settings.sleepWhenHoldEnds = true
            #expect(storage.values["sleepWhenHoldEnds"] as? Bool == true && threads.holdEndSleepEnabled)
        }
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(settings.sleepWhenHoldEnds && threads.holdEndSleepEnabled)
        }
        do {
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            storage.values["sleepWhenHoldEnds"] = "yes"
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(!settings.sleepWhenHoldEnds && !threads.holdEndSleepEnabled)
        }
    }
}

extension SettingsStoreTests {
    @Test("Legacy Tightest aliases decode without writes; the first edit writes only the new key")
    func legacyTightest() {
        for saved in [["tightestCodex"], ["tightestClaude"], ["tightestCodex", "tightestClaude"],
                      ["codex2Weekly", "tightestCodex", "tightestClaude"]] {
            let storage = MemoryStorage.upgraded()
            storage.values = ["afterAgentsStop": 300.0, "menuBarUsageItems": saved,
                              "menuBarMode": "statusAndUsage", "menuBarShowUsage": "always"]
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            var expected = MenuBarLimit.allHighest
            if saved.contains("codex2Weekly") { expected.updateValue(nil, forKey: MenuBarLimit(.codex2, .window(.weekly))) }
            #expect(settings.menuBarLimits == expected)
            #expect(storage.values["menuBarUsageItems"] as? [String] == saved)
            #expect(Set(storage.values.keys).subtracting(accountDefaultsMigrationKeys) == ["afterAgentsStop", "menuBarUsageItems", "menuBarMode", "menuBarShowUsage"])
            #expect(settings.menuBarMode == .both && settings.menuBarShowUsage == .always)
            #expect(settings.menuBarCodexMarker == .subscript)
            settings.menuBarCodexMarker = .badge
            #expect(storage.values["menuBarUsageItems"] as? [String] == saved)
            let before = storage.values as NSDictionary
            settings.toggle(MenuBarLimit(.codex, .window(.fiveHour)))
            #expect(storage.values.filter { $0.key != "menuBarLimits" } as NSDictionary == before)
            #expect(storage.values["menuBarUsageItems"] as? [String] == saved)
            #expect((storage.values["menuBarLimits"] as? [String: String])?["codex:fiveHour"] == "default")
            #expect(settings.menuBarMode == .both && settings.menuBarShowUsage == .always)
        }
    }

    @Test("Highest used also shows: absent or invalid is Nothing else, nothing written on load, saved on change")
    func highestAlsoKey() {
        for stored in [nil, "bad"] as [String?] {
            let storage = MemoryStorage.upgraded()
            storage.values = ["afterAgentsStop": 300.0]
            if let stored { storage.values["menuBarHighestAlso"] = stored }
            let before = storage.values as NSDictionary
            let (threads, codex, claude) = stores()
            defer { threads.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(settings.menuBarHighestAlso == .nothingElse)
            #expect(settings.menuBarPreferences.highestAlso == .nothingElse)
            #expect(storage.values.filter { !accountDefaultsMigrationKeys.contains($0.key) } as NSDictionary == before)
            for also in MenuBarHighestAlso.allCases {
                settings.menuBarHighestAlso = also
                #expect(storage.values["menuBarHighestAlso"] as? String == also.rawValue)
                let reloaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
                #expect(reloaded.menuBarPreferences.highestAlso == also)
            }
        }
    }

    @Test("Marker round-trips while the retired scope key remains untouched")
    func newReadoutKeys() {
        for marker in MenuBarCodexMarker.allCases {
            do {
                let storage = MemoryStorage.upgraded()
                storage.values = ["afterAgentsStop": 300.0, "menuBarCodexMarker": "bad", "menuBarTightestScope": "bad"]
                let (threads, codex, claude) = stores()
                defer { threads.stop() }
                let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
                #expect(settings.menuBarCodexMarker == .subscript)
                settings.menuBarCodexMarker = marker
                let reloaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
                #expect(reloaded.menuBarPreferences.codexMarker == marker)
                #expect(storage.values["menuBarTightestScope"] as? String == "bad")
            }
        }
    }
}

extension SettingsStoreTests {
    @Test("Load and unrelated edits never rewrite mode, selection or retired scope")
    func ui3StorageCompatibility() {
        let menuKeys = Set(["menuBarMode", "menuBarUsageItems", "menuBarLimits", "menuBarTightestScope"])
        for mode in [nil, "statusOnly", "statusAndUsage", "usage", "invalid"] as [String?] {
            for items in [nil, [], ["tightest"], ["tightestCodex"], ["tightestClaude"], ["invalid"]] as [[String]?] {
                let storage = MemoryStorage.upgraded()
                storage.values = ["menuBarTightestScope": "overall", "waitingGrace": 900.0]
                storage.values["menuBarMode"] = mode
                storage.values["menuBarUsageItems"] = items
                let (threads, codex, claude) = stores()
                defer { threads.stop() }
                defer { threads.stop(); codex.stop(); claude.stop() }
                let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
                #expect(Set(storage.writes).isDisjoint(with: menuKeys))
                #expect(settings.menuBarMode == mode.flatMap(MenuBarMode.init(rawValue:)) ?? .both)
                #expect(settings.menuBarLimits == MenuBarLimit.migrate(items))
                settings.pollInterval = 5
                #expect(Set(storage.writes).isDisjoint(with: menuKeys))
                #expect(storage.values["menuBarTightestScope"] as? String == "overall")
                settings.menuBarMode = .usage
                #expect(storage.values["menuBarMode"] as? String == "usage")
                settings.menuBarLimits = MenuBarLimit.allHighest
                #expect(storage.values["menuBarUsageItems"] as? [String] == items)
                #expect(storage.values["menuBarLimits"] as? [String: String]
                    == ["codex:highest": "default", "codex2:highest": "default", "claude:highest": "default", "claude2:highest": "default"])
            }
        }
    }

    @Test("Legacy values survive reconstruction in a disposable defaults suite")
    func ui3DefaultsSuite() throws {
        let suite = DisposableDefaults.suite("test")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { DisposableDefaults.remove(suite) }
        defaults.set("statusOnly", forKey: "menuBarMode")
        defaults.set(["tightestClaude"], forKey: "menuBarUsageItems")
        defaults.set("overall", forKey: "menuBarTightestScope")
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        defer { threads.stop(); codex.stop(); claude.stop() }
        let settings = SettingsStore(storage: defaults, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.menuBarMode == .status && settings.menuBarLimits == MenuBarLimit.allHighest)
        settings.pollInterval = 5
        #expect(defaults.string(forKey: "menuBarMode") == "statusOnly")
        #expect(defaults.stringArray(forKey: "menuBarUsageItems") == ["tightestClaude"])
        #expect(defaults.string(forKey: "menuBarTightestScope") == "overall")
    }
}

extension SettingsStoreTests {
    @Test("Marker toggles migrate old choices without writes, default, and round trip with the position")
    func limitMarkerStorage() {
        let (threads, codex, claude) = stores()
        defer { threads.stop(); codex.stop(); claude.stop() }
        let storage = MemoryStorage.upgraded()
        let fiveKey = SettingsStore.Key.menuBarFiveHourMarker
        let weeklyKey = SettingsStore.Key.menuBarWeeklyMarker
        let positionKey = SettingsStore.Key.menuBarMarkerPosition
        // (stored value, five-hour on, weekly on): "none" is off, any other old choice is on.
        let cases: [(Any?, Bool, Bool)] = [
            (nil, false, true), ("none", false, false), ("text:w", true, true), ("symbol:clock.fill", true, true),
            ("symbol:7.square", true, true), (true, true, true), (false, false, false), (1, false, true),
        ]
        for (value, five, weekly) in cases {
            storage.values[fiveKey] = value
            storage.values[weeklyKey] = value
            storage.values[positionKey] = "sideways"
            storage.writes = []
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(settings.menuBarFiveHourMarker == five, "\(String(describing: value))")
            #expect(settings.menuBarWeeklyMarker == weekly, "\(String(describing: value))")
            #expect(settings.menuBarMarkerPosition == .inline)
            #expect(!storage.writes.contains(fiveKey) && !storage.writes.contains(weeklyKey) && !storage.writes.contains(positionKey))
        }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        for five in [false, true] {
            for weekly in [false, true] {
                for position in MenuBarMarkerPosition.allCases {
                    settings.menuBarFiveHourMarker = five
                    settings.menuBarWeeklyMarker = weekly
                    settings.menuBarMarkerPosition = position
                    let loaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
                    #expect(loaded.menuBarPreferences.fiveHourMarker == five)
                    #expect(loaded.menuBarPreferences.weeklyMarker == weekly)
                    #expect(loaded.menuBarPreferences.markerPosition == position)
                    #expect(storage.values[fiveKey] as? Bool == five)
                    #expect(storage.values[weeklyKey] as? Bool == weekly)
                    #expect(storage.values[positionKey] as? String == position.rawValue)
                }
            }
        }
    }
}


extension SettingsStoreTests {
    @Test("Notification master defaults on and preserves every event choice")
    func notificationMaster() {
        let storage = MemoryStorage.upgraded()
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(settings.notificationsEnabled)
        let prefs = settings.notificationPrefs
        settings.notificationsEnabled = false
        #expect(settings.notificationPrefs == prefs)
        let loaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        #expect(!loaded.notificationsEnabled && loaded.notificationPrefs == prefs)
        #expect(storage.writes.filter { !accountDefaultsMigrationKeys.contains($0) } == ["notificationsEnabled"])
        loaded.notificationsEnabled = true
        #expect(storage.values["notificationsEnabled"] as? Bool == true)
    }
}


extension SettingsStoreTests {
    @Test("Account defaults: sparse upgrade, real installation shape, empty fresh and existing marker")
    func accountDefaultsMigration() {
        let folderKeys: Set<String> = ["codex2ConfigDirectory", "claude2ConfigDirectory"]
        let cases: [([String: Any], [Bool], Set<String>)] = [
            (["menuBarMode": "usage"], [true, true, true, false], accountDefaultsMigrationKeys),
            (["timedHoldPresets": [15, 30]], [true, true, true, false], accountDefaultsMigrationKeys),
            (["keepUsageHistory": true, "claude2Enabled": true], [true, true, true, true], accountDefaultsMigrationKeys.subtracting(["claude2Enabled"])),
            (["keepUsageHistory": false, "claude2Enabled": false], [true, true, true, false], accountDefaultsMigrationKeys.subtracting(["claude2Enabled"])),
            ([:], [false, false, false, false], accountDefaultsMigrationKeys.subtracting(folderKeys)),
            (["accountDefaultsVersion": 1], [false, false, false, false], folderKeys.union(["accountDefaultsVersion"])),
            (["accountDefaultsVersion": 2], [false, false, false, false], []),
            (["codexEnabled": "invalid", "claudeEnabled": false, "claude2Enabled": "invalid"], [true, true, false, false], accountDefaultsMigrationKeys.subtracting(["claudeEnabled"]))
        ]
        for (values, expected, writes) in cases {
            let storage = MemoryStorage()
            storage.values = values
            let (threads, codex, claude) = stores()
            defer { threads.stop(); codex.stop(); claude.stop() }
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(AccountRef.allCases.map(settings.isEnabled) == expected + [false, false])
            // The setup marker is classified on every first load; it isn't an account default.
            #expect(Set(storage.writes) == writes.union(["setupVersion"]))
            #expect(settings.menuBarLimits == MenuBarLimit.defaultSelection)
            if !writes.isEmpty { #expect(storage.writes.filter { $0 != "setupVersion" }.last == "accountDefaultsVersion") }
            storage.writes = []
            let reloaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(AccountRef.allCases.map(reloaded.isEnabled) == expected + [false, false])
            #expect(storage.writes.isEmpty)
        }
    }
}


extension SettingsStoreTests {
    @Test("Version 2 keeps an upgrade's earlier second-account folders; a fresh store gets none")
    func folderPin() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        func load(_ values: [String: Any]) -> (SettingsStore, MemoryStorage) {
            let storage = MemoryStorage()
            storage.values = values
            let (threads, codex, claude) = stores()
            defer { threads.stop(); codex.stop(); claude.stop() }
            return (SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude, userHome: home), storage)
        }
        // This Mac: version 1, both second accounts on, no folder ever saved.
        let (mac, macStorage) = load(["accountDefaultsVersion": 1, "codexEnabled": true, "codex2Enabled": true,
                                      "claudeEnabled": true, "claude2Enabled": true])
        #expect(mac.codex2Folder == "~/.codex-secondary" && mac.claude2Folder == "~/.claude-alt")
        #expect(mac.codex2FolderURL?.path == "/Users/tester/.codex-secondary" && mac.claude2FolderURL?.path == "/Users/tester/.claude-alt")
        #expect(mac.codex2Enabled && mac.claude2Enabled && mac.codexEnabled && mac.claudeEnabled)
        #expect(macStorage.values["accountDefaultsVersion"] as? Int == 2)
        #expect(Set(macStorage.writes) == ["accountDefaultsVersion", "codex2ConfigDirectory", "claude2ConfigDirectory", "setupVersion"])

        // A folder the user already saved is kept; only the missing one is pinned.
        let (saved, savedStorage) = load(["accountDefaultsVersion": 1, "codex2ConfigDirectory": "~/.codex-work"])
        #expect(saved.codex2Folder == "~/.codex-work" && saved.claude2Folder == "~/.claude-alt")
        #expect(!savedStorage.writes.contains("codex2ConfigDirectory"))

        // Fresh: no folder, every account off, version 2.
        let (fresh, freshStorage) = load([:])
        #expect(fresh.codex2Folder == nil && fresh.claude2Folder == nil && fresh.allAccountsOff)
        #expect(fresh.codex2FolderURL == nil && fresh.claude2FolderURL == nil)
        #expect(freshStorage.values["accountDefaultsVersion"] as? Int == 2)
        #expect(freshStorage.values["codex2ConfigDirectory"] == nil && freshStorage.values["claude2ConfigDirectory"] == nil)

        // Version 2 never pins again, even with saved settings and no folder.
        let (later, laterStorage) = load(["accountDefaultsVersion": 2, "pollInterval": 2.0, "setupVersion": 1])
        #expect(later.codex2Folder == nil && later.claude2Folder == nil && laterStorage.writes.isEmpty)
    }

    @Test("Saved list round-trips unreported models, off accounts and inherited versus explicit rules")
    func limitListRoundTrip() {
        let original = ["codex:fiveHour": "default", "codex2:weekly": "atLeast75", "claude:highest": "always",
                        "claude:model:opus 4": "staleOrFailing", "claude2:model:fable": "atLeast90"]
        let storage = MemoryStorage.upgraded()
        storage.values["menuBarLimits"] = original
        storage.values["codex2Enabled"] = false
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        let list = MenuBarLimitList(settings: settings, claude: claude, claude2: settings.claude2Store, antigravity: settings.antigravityStore)
        let opus = MenuBarLimit(.claude, .window(.model("opus 4")))
        #expect(list.rows.count == original.count)
        #expect(list.detail(for: opus) == "Not reported now")
        #expect(list.detail(for: MenuBarLimit(.codex2, .window(.weekly))) == "Off")
        #expect(storage.values["menuBarLimits"] as? [String: String] == original)
        #expect(!list.additions(for: .claude).contains(opus))
        let weekly = MenuBarLimit(.claude, .window(.weekly))
        settings.toggle(weekly)
        settings.setRule(.atLeast50, for: weekly)
        settings.menuBarShowUsage = .atLeast90
        var expected = original
        expected[weekly.rawValue] = "atLeast50"
        #expect(storage.values["menuBarLimits"] as? [String: String] == expected)
        settings.toggle(weekly)
        #expect(storage.values["menuBarLimits"] as? [String: String] == original)
        for rule in [nil] + MenuBarShowUsage.allCases.map(Optional.some) {
            settings.setRule(rule, for: opus)
            expected = original
            expected[opus.rawValue] = rule?.rawValue ?? "default"
            let loaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(MenuBarLimit.storageValue(loaded.menuBarLimits) == expected)
        }
    }

    @Test("Fresh-install default menu-bar rows remain visible and labelled Off")
    func freshLimitRows() {
        let (threads, codex, claude) = stores()
        defer { threads.stop() }
        let settings = SettingsStore(storage: MemoryStorage(), threadStore: threads, codexStore: codex, claudeStore: claude)
        let list = MenuBarLimitList(settings: settings, claude: claude, claude2: settings.claude2Store, antigravity: settings.antigravityStore)
        #expect(list.rows == MenuBarLimit.defaultSelection.keys.sorted())
        #expect(list.rows.allSatisfy { list.detail(for: $0) == "Off" })
    }
}


extension SettingsStoreTests {
    @Test("Marker scope defaults without writes and persists both modes")
    func markerScopeStorage() {
        let (threads, codex, claude) = stores()
        defer { threads.stop(); codex.stop(); claude.stop() }
        let storage = MemoryStorage.upgraded()
        let key = SettingsStore.Key.menuBarMarkerScope
        for value: Any? in [nil, "unknown", false, 1] {
            storage.values[key] = value
            storage.writes = []
            let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(settings.menuBarMarkerScope == .allLimits)
            #expect(settings.menuBarPreferences.markerScope == .allLimits)
            #expect(!storage.writes.contains(key))
        }
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        for scope in MenuBarMarkerScope.allCases {
            settings.menuBarMarkerScope = scope
            #expect(storage.values[key] as? String == scope.rawValue)
            let loaded = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
            #expect(loaded.menuBarPreferences.markerScope == scope)
        }
        #expect(SettingsStore.Key.all.contains(key))
    }
}
