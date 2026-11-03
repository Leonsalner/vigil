import Foundation
import Testing
@testable import Vigil

private final class Codex2Log: @unchecked Sendable {
    private let lock = NSLock()
    private var accounts: [String] = []
    func record(_ account: CodexAccountID) { lock.withLock { accounts.append(account.rawValue) } }
    func count(_ account: CodexAccountID) -> Int { lock.withLock { accounts.filter { $0 == account.rawValue }.count } }
}

private final class Codex2Storage: SettingsStorage {
    static func upgraded() -> Codex2Storage {
        let storage = Codex2Storage()
        storage.values["pollInterval"] = 2.0
        return storage
    }
    var values: [String: Any] = [:]
    var writes: [String] = []
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { writes.append(key); values[key] = value }
}

private func snapshot() -> CodexUsageSnapshot {
    let now = Date()
    return CodexUsageSnapshot(
        limitID: "codex", fiveHour: nil,
        weekly: UsageWindow(durationMinutes: 10_080, usedPercent: 5, resetsAt: nil, observedAt: now), receivedAt: now)
}

@MainActor
@Suite("Codex 2 toggle and folder (CA3)")
struct Codex2AccountTests {
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    private func store(_ log: Codex2Log) -> CodexUsageStore {
        CodexUsageStore(
            clock: { ContinuousClock().now }, wallClock: Date.init,
            probe: { account in log.record(account); return snapshot() },
            homeCheck: { _ in true })
    }

    private func threads() -> ThreadStore {
        ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(
                create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }))
    }

    private func claude() -> ClaudeUsageStore {
        ClaudeUsageStore(clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.timedOut })
    }

    @Test("Off: no codex2 probe, slot or menu-bar input; on probes it again")
    func toggleOff() async {
        let log = Codex2Log()
        let codex = store(log)
        let tracker = threads()
        defer { tracker.stop() }
        let storage = Codex2Storage()
        storage.values[SettingsStore.Key.codex2Enabled] = false
        let settings = SettingsStore(storage: storage, threadStore: tracker, codexStore: codex, claudeStore: claude())
        #expect(!settings.codex2Enabled && !codex.codex2Enabled)
        codex.start(scheduleTimer: false)
        await settle()
        #expect(log.count(.codex) == 1 && log.count(.codex2) == 0)
        #expect(codex.availability(.codex2) == .notSetUp && !codex.refresh(account: .codex2) && !codex.canRefresh(.codex2))
        let input = MenuBarInputAdapter.account(.codex2, codex, nickname: nil)
        #expect(input.availability == .notSetUp && input.windows.isEmpty)

        settings.codex2Enabled = true
        await settle()
        #expect(log.count(.codex2) == 1 && codex.row(for: .codex2).snapshot != nil)

        settings.codex2Enabled = false
        #expect(codex.row(for: .codex2).snapshot == nil && codex.availability(.codex2) == .notSetUp)
        #expect(storage.values[SettingsStore.Key.codex2Enabled] as? Bool == false)
    }

    @Test("Upgrade with absent keys: on, the earlier folder kept, only migration keys written")
    func defaults() {
        let tracker = threads()
        defer { tracker.stop() }
        let storage = Codex2Storage.upgraded()
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let codex = store(Codex2Log())
        let settings = SettingsStore(storage: storage, threadStore: tracker, codexStore: codex, claudeStore: claude(), userHome: home)
        #expect(settings.codex2Enabled && codex.codex2Enabled)
        #expect(settings.codex2Folder == "~/.codex-secondary")
        #expect(settings.codex2FolderURL?.path == "/Users/tester/.codex-secondary")
        #expect(codex.codex2Home.url?.path == "/Users/tester/.codex-secondary")
        #expect(Set(storage.writes).isSubset(of: accountDefaultsMigrationKeys))

        #expect(settings.setCodex2Folder("~/.codex") == .firstCodexAccountFolder)
        #expect(Set(storage.writes).isSubset(of: accountDefaultsMigrationKeys) && settings.codex2Folder == "~/.codex-secondary")
        #expect(settings.setCodex2Folder("/Users/tester/.codex-work/") == nil)
        #expect(settings.codex2Folder == "~/.codex-work" && codex.codex2Home.url?.path == "/Users/tester/.codex-work")
        #expect(storage.values[SettingsStore.Key.codex2ConfigDirectory] as? String == "~/.codex-work")
    }

    @Test("Folder rules: reserved folders in any case, outside home, missing input")
    func validator() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        func check(_ text: String, _ provider: AccountFolder.Provider = .codex) -> Result<String, AccountFolder.Problem> {
            do { return .success(try AccountFolder.validate(text, provider: provider, userHome: home).url.path) }
            catch { return .failure(error as! AccountFolder.Problem) }
        }
        #expect(check("~/.codex-secondary") == .success("/Users/tester/.codex-secondary"))
        #expect(check("") == .failure(.empty))
        #expect(check("/tmp/x") == .failure(.outsideHome))
        for spelling in ["~/.codex", "~/.Codex", "~/.CODEX/sub"] { #expect(check(spelling) == .failure(.firstCodexAccountFolder)) }
        for spelling in ["~/.t3", "~/.T3", "~/.claude", "~/.Claude-alt", "~/.CLAUDE.json"] { #expect(check(spelling) == .failure(.reserved)) }
        // Claude 2 mirrors it: ~/.t3 and ~/.codex* in any case stay blocked.
        #expect(check("~/.T3", .claude) == .failure(.reserved) && check("~/.Codex-x", .claude) == .failure(.reserved))
        #expect(check("~/.Claude", .claude) == .failure(.firstAccountFolder))
    }

    @Test("A missing Codex 2 folder is reported, never created")
    func missingFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-codex2-\(UUID().uuidString)")
        let missing = root.appendingPathComponent(".codex-secondary", isDirectory: true)
        #expect(!UsageSetupCheck.directoryExists(missing))
        let status = Codex2Status.resolve(problem: nil, folderExists: false, row: CodexUsageRow(account: .codex2),
                                          folderText: "~/.codex-secondary", age: nil)
        #expect(status?.text == "Folder not found" && status?.warning == true)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test("On with no folder chosen asks for one")
    func noFolderStatus() {
        let codex = Codex2Status.resolve(problem: nil, folderExists: false, row: CodexUsageRow(account: .codex2), folderText: nil, age: nil)
        #expect(codex?.text == "Choose a folder" && codex?.warning == true)
        let claude = Claude2Status.resolve(problem: nil, folderExists: false, row: ClaudeUsageRow(), isPaused: false,
                                           sameLogin: false, folderText: nil, age: nil)
        #expect(claude?.text == "Choose a folder" && claude?.warning == true)
    }

    @Test("Status text retains login hints")
    func summary() {
        var login = CodexUsageRow(account: .codex2); login.apply(error: .loginRequired)
        let status = Codex2Status.resolve(problem: nil, folderExists: true, row: login, folderText: "~/.codex-secondary", age: nil)
        #expect(status?.text == "Login required — run CODEX_HOME=~/.codex-secondary codex login" && status?.warning == true)
        #expect(Codex2Status.resolve(problem: nil, folderExists: true, row: CodexUsageRow(account: .codex2),
                                     folderText: "~/.codex-secondary", age: nil) == nil)
    }

    @Test("Status icon: a check only beside OK, never beside Not set up or Reading usage…")
    func statusIcon() {
        var reading = CodexUsageRow(account: .codex2); reading.isRefreshing = true
        let refreshing = Codex2Status.resolve(problem: nil, folderExists: true, row: reading, folderText: "~/.codex-secondary", age: nil)
        #expect(refreshing?.text == "Reading usage…")
        #expect(refreshing.flatMap(AccountStatusRow.symbol(for:)) == nil)
        #expect(AccountStatusRow.symbol(for: ("Not set up", false)) == nil)
        #expect(AccountStatusRow.symbol(for: ("OK · updated 2 min ago", false)) == "checkmark.circle")
        #expect(AccountStatusRow.symbol(for: ("Folder not found", true)) == "exclamationmark.triangle.fill")
    }
}
