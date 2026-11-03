import Foundation
import Testing
@testable import Vigil

private final class SetupStorage: SettingsStorage {
    var values: [String: Any] = [:]
    var writes: [String] = []
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { writes.append(key); values[key] = value }
}

@MainActor
@Suite("Setup assistant state (SU1)")
struct SetupStateTests {
    private func load(_ storage: SetupStorage) -> SettingsStore {
        let threads = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
        )
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: Date.init, probe: { _ in throw CodexUsageError.timedOut })
        let claude = ClaudeUsageStore(clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.timedOut })
        return SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude,
                             userHome: URL(fileURLWithPath: "/Users/tester", isDirectory: true))
    }

    @Test("Fresh install: pending, and every account still off")
    func fresh() {
        let storage = SetupStorage()
        let settings = load(storage)
        #expect(settings.setupPending)
        #expect(storage.values["setupVersion"] as? Int == 0)
        // Writing the marker must not make the store look like an upgrade.
        #expect(settings.allAccountsOff && settings.codex2Folder == nil && settings.claude2Folder == nil)
    }

    @Test("Any saved known key is an upgrade: done, silently")
    func upgrade() {
        for key in ["pollInterval", "accountDefaultsVersion", "menuBarMode", "timedHoldPresets"] {
            let storage = SetupStorage()
            storage.values[key] = key == "menuBarMode" ? "usage" : 1
            let settings = load(storage)
            #expect(!settings.setupPending, "\(key)")
            #expect(storage.values["setupVersion"] as? Int == 1)
        }
    }

    @Test("A saved setupVersion is respected")
    func existing() {
        let pending = SetupStorage()
        pending.values = ["setupVersion": 0, "pollInterval": 2.0]
        #expect(load(pending).setupPending && !pending.writes.contains("setupVersion"))
        let done = SetupStorage()
        done.values = ["setupVersion": 1]
        #expect(!load(done).setupPending && !done.writes.contains("setupVersion"))
    }

    @Test("Partial fresh progress stays pending across a relaunch until Done or Skip")
    func partialProgress() {
        let storage = SetupStorage()
        let first = load(storage)
        first.notificationsEnabled = false
        first.setCodex2Folder("~/.codex-work")
        let relaunched = load(storage)
        #expect(relaunched.setupPending && relaunched.allAccountsOff && relaunched.codex2Folder == "~/.codex-work")
        relaunched.markSetupDone()
        #expect(!relaunched.setupPending && storage.values["setupVersion"] as? Int == 1)
        #expect(!load(storage).setupPending)
        storage.writes = []
        relaunched.markSetupDone()
        #expect(storage.writes.isEmpty)
    }
}
