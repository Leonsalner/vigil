import Foundation
import Testing
@testable import Vigil

@MainActor
private struct SettingsRig {
    let threads: ThreadStore
    let codex: CodexUsageStore
    let claude: ClaudeUsageStore
    let second: ClaudeUsageStore
    let settings: SettingsStore

    init(_ defaults: UserDefaults) {
        threads = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-bughunt"),
            powerAssertion: PowerAssertionController(operations: .init(
                create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 }
            )),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in
                (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8))
            })
        )
        codex = CodexUsageStore(
            clock: { ContinuousClock().now }, wallClock: Date.init,
            probe: { _ in throw CancellationError() }, homeCheck: { _ in false }
        )
        claude = ClaudeUsageStore(
            clock: { ContinuousClock().now }, probe: { throw CancellationError() },
            setupCheck: { .init(configExists: false, executableExists: false) }
        )
        second = ClaudeUsageStore(
            account: .claude2, clock: { ContinuousClock().now }, probe: { throw CancellationError() },
            setupCheck: { .init(configExists: false, executableExists: false) }
        )
        settings = SettingsStore(
            storage: defaults, threadStore: threads, codexStore: codex, claudeStore: claude,
            claude2Store: second, userHome: URL(fileURLWithPath: "/Users/vigil-bughunt")
        )
    }

    func stop() { threads.stop(); codex.stop(); claude.stop(); second.stop() }
}

@MainActor
@Suite("Bug hunt: settings persistence and validation")
struct BugHuntSettingsTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "com.leon.vigil.bughunt.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test("Legacy migrations are stable through two real UserDefaults reconstructions")
    func migrationsTwice() throws {
        try withDefaults { defaults in
            defaults.set(900.0, forKey: "waitingGrace")
            defaults.set(["codexWeekly", "codexWeekly", "claudeOpusWeekly"], forKey: "menuBarUsageItems")
            defaults.set([1, 9_999], forKey: "timedHoldPresets")
            let expected: MenuBarLimit.Selection = [
                MenuBarLimit(.codex, .window(.weekly)): nil,
                MenuBarLimit(.claude, .window(.model("opus"))): nil,
            ]
            for _ in 0..<2 {
                let r = SettingsRig(defaults)
                defer { r.stop() }
                #expect(r.settings.afterAgentsStop == 900)
                #expect(r.settings.menuBarLimits == expected)
                #expect(defaults.double(forKey: "afterAgentsStop") == 900)
                #expect(defaults.double(forKey: "waitingGrace") == 900)
                #expect(defaults.object(forKey: "menuBarLimits") == nil)
                #expect(defaults.array(forKey: "timedHoldPresets") as? [Int] == [1, 9_999])
                #expect(SettingsStore.defaultTimedHoldPresets == [15, 30, 60, 120])
            }
        }
    }

    @Test("Explicit empty current selection wins over nonempty legacy data")
    func emptySelectionWins() throws {
        try withDefaults { defaults in
            defaults.set([String: String](), forKey: "menuBarLimits")
            defaults.set(["tightest"], forKey: "menuBarUsageItems")
            let r = SettingsRig(defaults)
            defer { r.stop() }
            #expect(r.settings.menuBarLimits.isEmpty)
        }
    }

    @Test("Future and corrupt entries are isolated; invalid scalar settings fall back")
    func corruptSavedValues() throws {
        try withDefaults { defaults in
            defaults.set(["codex:weekly": "default", "claude:highest": "future-rule",
                          "claude3:weekly": "always", "claude:model:": "always"], forKey: "menuBarLimits")
            defaults.set(["codex": "Work", "codex2": "", "claude": 7,
                          "claude2": String(repeating: "x", count: 25)], forKey: "accountNicknames")
            defaults.set(["codex": "text:é1", "codex2": "text:123", "claude": "symbol:",
                          "claude2": "future:star"], forKey: "menuBarAccountBadges")
            defaults.set(-10, forKey: "usageCadence")
            defaults.set("", forKey: "pollInterval")
            defaults.set(75, forKey: "notifyUsageThreshold")
            defaults.set("future", forKey: "notifyProviderIncident")
            let r = SettingsRig(defaults)
            defer { r.stop() }
            #expect(r.settings.menuBarLimits == [MenuBarLimit(.codex, .window(.weekly)): nil])
            #expect(r.settings.nicknames == [.codex: "Work"])
            #expect(r.settings.menuBarAccountBadges == [.codex: .text("é1")])
            #expect(r.settings.usageCadence == 300 && r.settings.pollInterval == 2)
            #expect(r.settings.notifyUsageThreshold == 90 && r.settings.notifyProviderIncident)
            #expect(defaults.integer(forKey: "notifyUsageThreshold") == 75)
            #expect(defaults.string(forKey: "notifyProviderIncident") == "future")
        }
    }

    @Test("All four accounts can be disabled without losing names, badges or selections")
    func everyAccountOffRoundTrip() throws {
        try withDefaults { defaults in
            let r = SettingsRig(defaults)
            defer { r.stop() }
            for account in AccountRef.allCases {
                r.settings.setNickname("🧑‍💻 \(account.rawValue)", for: account)
                r.settings.setBadge(.text("é7"), for: account)
                r.settings.setEnabled(false, for: account)
            }
            let names = r.settings.nicknames
            let badges = r.settings.menuBarAccountBadges
            let limits = r.settings.menuBarLimits
            #expect(r.settings.allAccountsOff && r.settings.enabledAccounts.isEmpty)
            #expect(r.settings.providerStatus.enabled.isEmpty)
            #expect(r.codex.enabledAccounts.isEmpty && !r.claude.isEnabled && !r.second.isEnabled)
            #expect(!UsageRefresh.canRefresh(codex: r.codex, claude: [r.claude, r.second]))
            let reloaded = SettingsRig(defaults)
            defer { reloaded.stop() }
            #expect(reloaded.settings.allAccountsOff)
            #expect(reloaded.settings.nicknames == names)
            #expect(reloaded.settings.menuBarAccountBadges == badges)
            #expect(reloaded.settings.menuBarLimits == limits)
        }
    }

    @Test("Unicode nickname and badge normalization is bounded and idempotent")
    func unicodeAndLongText() {
        let nickname = String(repeating: "🧑‍💻e\u{301}", count: 500)
        let normalized = AccountNickname.normalize(" \n" + nickname + "\u{0} ")
        #expect(normalized == String(nickname.prefix(24)))
        #expect(normalized.flatMap(AccountNickname.normalize) == normalized)
        #expect(AccountNickname.normalize(" \n\r\t\u{0}") == nil)
        #expect(AccountNickname.normalize("A\r\nB\u{0}C") == "A B C")
        #expect(MenuBarAccountBadge.normalizedText("🧑‍💻e\u{301}９" + String(repeating: "x", count: 10_000)) == "e\u{301}９")
        #expect(MenuBarAccountBadge(storageValue: "text:🧑‍💻") == .default)
        #expect(MenuBarAccountBadge(storageValue: "text:" + String(repeating: "x", count: 10_000)) == .default)
    }

    @Test("Invalid folder edits keep the previous persisted folder")
    func rejectedFolderEdits() throws {
        try withDefaults { defaults in
            let r = SettingsRig(defaults)
            defer { r.stop() }
            #expect(r.settings.setCodex2Folder("~/work/codex") == nil)
            #expect(r.settings.setClaude2Folder("~/work/claude") == nil)
            for raw in ["", "~", "~/../elsewhere", "~/.T3/nested", "~/.CLAUDE/nested"] {
                #expect(r.settings.setCodex2Folder(raw) != nil, "\(raw)")
            }
            for raw in ["", "~", "~/../elsewhere", "~/.T3/nested", "~/.CODEX-work/nested"] {
                #expect(r.settings.setClaude2Folder(raw) != nil, "\(raw)")
            }
            #expect(defaults.string(forKey: "codex2ConfigDirectory") == "~/work/codex")
            #expect(defaults.string(forKey: "claude2ConfigDirectory") == "~/work/claude")
        }
    }

    @Test("A symlink alias cannot bypass reserved-folder validation")
    func reservedFolderSymlink() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-bughunt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let reserved = home.appendingPathComponent(".t3")
        try FileManager.default.createDirectory(at: reserved, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("account-link"), withDestinationURL: reserved)
        let nested = reserved.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("nested-link"), withDestinationURL: nested)
        let other = home.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("fine-link"), withDestinationURL: other)
        for link in ["~/account-link", "~/nested-link"] {
            #expect(throws: AccountFolder.Problem.reserved) {
                try AccountFolder.validate(link, provider: .codex, userHome: home)
            }
            #expect(throws: AccountFolder.Problem.reserved) {
                try AccountFolder.validate(link, provider: .claude, userHome: home)
            }
        }
        // A harmless link is accepted and keeps the path as typed.
        let fine = try AccountFolder.validate("~/fine-link", provider: .codex, userHome: home)
        #expect(fine.text == "~/fine-link" && fine.url.lastPathComponent == "fine-link")
    }

    @Test("Every valid hold duration steps monotonically within bounds")
    func exhaustiveHoldStepper() {
        for value in HoldMinutes.range {
            let up = HoldMinutes.stepped(String(value), up: true)
            let down = HoldMinutes.stepped(String(value), up: false)
            #expect(HoldMinutes.range.contains(up) && HoldMinutes.range.contains(down))
            #expect(value == 1440 ? up == value : up > value)
            #expect(value == 1 ? down == value : down < value)
            #expect(up == 1440 || up.isMultiple(of: 15))
            #expect(down == 1 || down.isMultiple(of: 15))
        }
    }

    @Test("Hold parsing rejects overflow, signs, decimals and non-ASCII digits")
    func holdParseEdges() {
        for text in ["-1", "+15", "15.0", "1e2", "١٥", "１５", "1\u{0}", "1441", String(repeating: "9", count: 1_000)] {
            #expect(HoldMinutes.parse(text) == nil, "\(text.prefix(30))")
            #expect(HoldMinutes.stepped(text, up: true) == 15)
            #expect(HoldMinutes.stepped(text, up: false) == 1)
        }
        #expect(HoldMinutes.parse("\u{A0}00015\u{A0}") == 15)
        #expect(HoldMinutes.parse("1\u{200B}") == 1)
        #expect(HoldMinutes.parse("1440") == 1440)
    }

    @Test("Fallback symbol catalog applies the same 7 pt legibility rules as metadata")
    func fallbackSymbolLegibility() {
        let catalog = SymbolCatalog.fallback(resolves: { _ in true })
        let names = Set(catalog.names())
        let curated = Set(SymbolCatalog.shortcutsStyle)
        let illegible = names.filter {
            !curated.contains($0) && SymbolCatalog.isIllegibleAt7pt($0, hasFillSibling: names.contains($0 + ".fill"))
        }
        #expect(illegible.isEmpty, "Illegible fallback names: \(illegible.sorted())")
        for name in ["keyboard", "door.left.hand.closed", "antenna.radiowaves.left.and.right"] where !curated.contains(name) {
            #expect(!names.contains(name), "\(name)")
        }
    }
}
