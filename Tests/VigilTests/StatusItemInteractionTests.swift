import AppKit
import Combine
import Foundation
import Testing
@testable import Vigil

@MainActor
@Suite("Status item interaction")
struct StatusItemInteractionTests {
    private func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    }

    @Test("Right click and Control-click route to the menu; left and keyboard route to the panel")
    func classification() {
        #expect(StatusItemClick(event(.leftMouseUp)) == .primary)
        #expect(StatusItemClick(event(.rightMouseUp)) == .secondary)
        #expect(StatusItemClick(event(.leftMouseUp, .control)) == .secondary)
        #expect(StatusItemClick(event(.leftMouseUp, .command)) == .primary)
        #expect(StatusItemClick(nil) == .primary)
    }

    @Test("Left opens and closes; right never opens the panel, the only refresh path")
    func plans() {
        typealias Plan = StatusItemClick.Plan
        #expect(StatusItemClick.primary.plan(panelShown: false) == Plan(openPanel: true))
        #expect(StatusItemClick.primary.plan(panelShown: true) == Plan(closePanel: true))
        #expect(StatusItemClick.secondary.plan(panelShown: false) == Plan(showMenu: true))
        #expect(StatusItemClick.secondary.plan(panelShown: true) == Plan(closePanel: true, showMenu: true))
        // After a right click on an open panel, the next left click opens it again.
        #expect(StatusItemClick.primary.plan(panelShown: false).openPanel)
    }

    @Test("Menu session tracks refresh eligibility only while open, then stops and clears highlight")
    func session() {
        let changes = PassthroughSubject<Void, Never>()
        final class Flag { var enabled = false }
        let flag = Flag()
        var closed = 0
        let menu = PanelMenuBuilder.menu([
            .item(title: "Refresh usage", shortcut: "r", enabled: false, toolTip: "Ready in 15s", action: {}),
        ])
        let session = StatusMenuSession(
            menu: menu, refreshState: { (flag.enabled, flag.enabled ? nil : "Ready in 15s") },
            changes: changes.eraseToAnyPublisher(), onClose: { closed += 1 })
        #expect(!session.isTracking)
        session.menuWillOpen(menu)
        #expect(session.isTracking)
        #expect(session.refreshItem?.isEnabled == false)
        // The row keeps its title; the reason is its tooltip (B47 K3).
        #expect(session.refreshItem?.title == "Refresh usage" && session.refreshItem?.toolTip == "Ready in 15s")
        session.updateRefreshItem()
        #expect(session.refreshItem === menu.items[0])
        flag.enabled = true
        session.updateRefreshItem() // what the 1 s timer does
        #expect(session.refreshItem?.isEnabled == true && session.refreshItem?.toolTip == nil)
        #expect(session.refreshItem?.title == "Refresh usage")
        #expect(session.refreshItem === menu.items[0])
        session.menuDidClose(menu)
        #expect(!session.isTracking && closed == 1)
    }

    @Test("Building and opening the status menu starts no probe and no refresh")
    func noProbeOnMenu() async {
        let probes = Counter()
        let threads = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
        )
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: Date.init, probe: { _ in
            probes.increment(); throw CodexUsageError.cancelled
        }, homeCheck: { _ in true })
        let claude = ClaudeUsageStore(clock: { ContinuousClock().now }, probe: {
            probes.increment(); throw ClaudeUsageError.cancelled
        }, setupCheck: { .init(configExists: true, executableExists: true) })
        final class Storage: SettingsStorage {
            static func upgraded() -> Storage {
                let storage = Storage()
                storage.values["pollInterval"] = 2.0
                return storage
            }
            var values: [String: Any] = [:]
            func object(forKey key: String) -> Any? { values[key] }
            func set(_ value: Any?, forKey key: String) { values[key] = value }
        }
        let settings = SettingsStore(storage: Storage.upgraded(), threadStore: threads, codexStore: codex, claudeStore: claude)
        var refreshes = 0
        let nodes = PanelMenus.statusItem(
            store: threads, settings: settings,
            canRefresh: UsageRefresh.canRefresh(codex: codex, claude: claude),
            refreshDisabledReason: UsageRefresh.disabledReason(codex: codex, claude: claude),
            refresh: { refreshes += 1 }, openSettings: {}, custom: {}, quit: {})
        let menu = PanelMenuBuilder.menu(nodes)
        let session = StatusMenuSession(menu: menu, refreshState: { (UsageRefresh.canRefresh(codex: codex, claude: claude), nil) },
                                        changes: Empty().eraseToAnyPublisher(), onClose: {})
        session.menuWillOpen(menu)
        session.updateRefreshItem()
        session.menuDidClose(menu)
        for _ in 0..<10 { await Task.yield() }
        #expect(refreshes == 0 && probes.value == 0)
        #expect(threads.hold == .automatic)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
