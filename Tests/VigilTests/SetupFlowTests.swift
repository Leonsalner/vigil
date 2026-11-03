import AppKit
import SwiftUI
import Testing
@testable import Vigil

/// A fresh store with an injected temp home; nothing reads the real home, `~/.t3` or sudo.
@MainActor
final class SetupFixture {
    let home: URL
    let storage = ClarityStorage()
    let threads: ThreadStore
    let settings: SettingsStore
    let notificationClient = FixedNotificationClient(.notAllowedYet)
    let notificationAccess: NotificationAccess
    var sudoWorks = true
    var sleepDisabled = "0"

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-setup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var run: ClosedLidController.Run = { _, _ in (1, Data()) }
        threads = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { try run($0, $1) }))
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: Date.init, probe: { _ in throw CodexUsageError.timedOut })
        let claude = ClaudeUsageStore(clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.timedOut })
        settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude, userHome: home)
        notificationAccess = NotificationAccess(client: notificationClient, observesActivation: false)
        run = { [unowned self] executable, arguments in
            if executable == "/usr/bin/sudo" {
                guard self.sudoWorks else { return (1, Data()) }
                self.sleepDisabled = arguments.last ?? "0"
                return (0, Data())
            }
            return (0, Data("System-wide power settings:\n SleepDisabled \(self.sleepDisabled)\n".utf8))
        }
    }

    var environment: SetupEnvironment {
        SetupEnvironment(t3SettingsURL: home.appendingPathComponent("no-t3/settings.json"), user: "tester")
    }

    func stop() {
        threads.stop()
        try? FileManager.default.removeItem(at: home)
    }
}

@MainActor
@Suite("Setup assistant flow (SU1)")
struct SetupFlowTests {
    @Test("Continue and Back walk the pages in order and keep values; Skip marks done and closes")
    func pages() throws {
        let f = try SetupFixture()
        defer { f.stop() }
        #expect(f.settings.setupPending)
        let flow = SetupFlow(settings: f.settings)
        var closed = 0
        flow.close = { closed += 1 }
        #expect(flow.page == .welcome)
        for expected in SetupFlow.Page.allCases.dropFirst() {
            flow.next()
            #expect(flow.page == expected)
        }
        flow.next()
        #expect(flow.page == .done)
        flow.back()
        #expect(flow.page == .notifications)
        f.settings.notificationsEnabled = false
        flow.back()
        flow.next()
        #expect(!f.settings.notificationsEnabled && f.settings.setupPending)
        flow.restart()
        #expect(flow.page == .welcome)
        flow.back()
        #expect(flow.page == .welcome)
        flow.skip()
        #expect(!f.settings.setupPending && closed == 1)
        #expect(f.storage.values["setupVersion"] as? Int == 1)
    }

    @Test("Done and closing the window each mark setup done")
    func doneAndClose() throws {
        let f = try SetupFixture()
        defer { f.stop() }
        let flow = SetupFlow(settings: f.settings)
        var closed = 0
        flow.close = { closed += 1 }
        flow.finish()
        #expect(!f.settings.setupPending && closed == 1)

        let g = try SetupFixture()
        defer { g.stop() }
        var events: [String] = []
        let controller = SetupWindowController(settings: g.settings, notificationAccess: g.notificationAccess,
                                               environment: g.environment, openSettings: {},
                                               setPolicy: { events.append($0 == .regular ? "regular" : "accessory") },
                                               presentWindow: { _ in events.append("present") })
        let window = try #require(controller.window)
        #expect(window.contentRect(forFrameRect: window.frame).size == SetupWindowController.size)
        #expect(!window.styleMask.contains(.resizable))
        controller.flow.next()
        controller.show()
        #expect(controller.flow.page == .welcome && events == ["regular", "present"])
        #expect(g.settings.setupPending)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        #expect(!g.settings.setupPending && events.last == "accessory")
        #expect(!window.isVisible)
    }

    @Test("Done checklist: skipped until each part is set up; one keep-awake line")
    func checklist() async throws {
        let f = try SetupFixture()
        defer { f.stop() }
        func done(_ permission: NotificationPermission = .notAllowedYet, helper: URL? = nil) -> [Bool] {
            SetupChecklist.items(settings: f.settings, permission: permission, helper: helper).map(\.done)
        }
        #expect(SetupChecklist.items(settings: f.settings, permission: .notAllowedYet, helper: nil).map(\.title)
            == ["Accounts", "Command-line tool", "Closed lid", "Notifications"])
        #expect(done() == [false, false, false, false])
        f.settings.claudeEnabled = true
        f.settings.closedLidProtection = true
        #expect(f.settings.closedLid.state == .inactive)
        let helper = f.home.appendingPathComponent("Vigil.app/Contents/Helpers/vigil")
        try FileManager.default.createDirectory(at: f.home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: CLIPathLinkPath.path(f.home), withDestinationPath: helper.path)
        #expect(done(.allowed, helper: helper) == [true, true, true, true])
        f.sudoWorks = false
        f.settings.closedLid.recheck()
        #expect(done(.allowed, helper: helper)[2] == false)
        #expect(SetupChecklist.keepAwakeLine(f.settings) == "Stays awake 5 min after agents stop · pauses below 20% battery")
        #expect(SetupNotificationStatus.text(.notAllowedYet) == "Not asked")
    }

    @Test("Notifications switch persists the master setting and only asks before first permission")
    func notificationSwitch() async throws {
        let f = try SetupFixture()
        defer { f.stop() }
        await f.notificationAccess.refreshNow()
        #expect(SetupNotificationRow.setEnabled(false, settings: f.settings, access: f.notificationAccess) == nil)
        #expect(!f.settings.notificationsEnabled)
        await SetupNotificationRow.setEnabled(true, settings: f.settings, access: f.notificationAccess)?.value
        #expect(f.settings.notificationsEnabled && f.notificationClient.authorizationRequests == 1)
        for permission in [NotificationPermission.allowed, .offInSystemSettings, .unavailable] {
            f.notificationClient.permission = permission
            await f.notificationAccess.refreshNow()
            #expect(SetupNotificationRow.setEnabled(true, settings: f.settings, access: f.notificationAccess) == nil)
        }
        #expect(f.notificationClient.authorizationRequests == 1)
        f.settings.notificationsEnabled = false
        #expect(SetupChecklist.items(settings: f.settings, permission: .allowed, helper: nil).last?.done == false)
    }

    @Test("Closing either window keeps the Dock icon while the other window is open")
    func windowPolicy() {
        for otherOpen in [false, true] {
            #expect(AppDelegate.windowActivationPolicy(requested: .regular, otherWindowVisible: otherOpen) == .regular)
            #expect(AppDelegate.windowActivationPolicy(requested: .accessory, otherWindowVisible: otherOpen)
                    == (otherOpen ? .regular : .accessory))
        }
    }

    @Test("Every page renders at the fixed window size, light and dark")
    func render() throws {
        let f = try SetupFixture()
        defer { f.stop() }
        // The closed-lid page shows its busiest state: setup needed with every action.
        f.sudoWorks = false
        f.settings.closedLidProtection = true
        #expect(f.settings.closedLid.state == .setupNeeded)
        let flow = SetupFlow(settings: f.settings)
        for page in SetupFlow.Page.allCases {
            while flow.page != page { flow.next() }
            for dark in [false, true] {
                let view = SetupView(flow: flow, settings: f.settings, notificationAccess: f.notificationAccess,
                                     environment: f.environment, openSettings: {})
                    .environment(\.colorScheme, dark ? .dark : .light)
                let size = try clarityHostedPNG(view, size: SetupWindowController.size, name: "setup-\(page)-\(dark)")
                #expect(size == SetupWindowController.size)
            }
        }
        // Rendering never marks setup done or turns an account on.
        #expect(f.settings.setupPending && f.settings.allAccountsOff)
    }
}

private enum CLIPathLinkPath {
    static func path(_ home: URL) -> String { home.appendingPathComponent(".local/bin/vigil").path }
}

@Suite("Setup folder suggestions (SU1)")
struct SetupFolderSuggestionsTests {
    @Test("T3 homes first, then home-folder names; directories only, validated, primaries excluded")
    func suggestions() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-suggest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        for folder in [".codex", ".codex-secondary", ".codex-work", ".codex-t3", ".claude", ".claude-alt", ".claude-work", ".t3", "Documents"] {
            try manager.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in [".codexrc", ".claude.json"] {
            try Data().write(to: home.appendingPathComponent(file))
        }
        let settings = home.appendingPathComponent("t3-settings.json")
        try Data("""
        {"providerInstances":{
          "b":{"driver":"codex","config":{"homePath":"~/.codex-t3"}},
          "a":{"driver":"codex","config":{"homePath":"~/.codex-missing"}},
          "c":{"driver":"codex","config":{"homePath":"/tmp/elsewhere"}},
          "d":{"driver":"claudeAgent","config":{"homePath":"\(home.path)/.claude-alt/"}},
          "e":{"driver":"claudeAgent","config":{"homePath":"~/.claude"}},
          "f":{"driver":"grok","config":{"homePath":"~/.codex-work"}}
        }}
        """.utf8).write(to: settings)
        #expect(SetupFolderSuggestions.suggestions(.codex, userHome: home, t3SettingsURL: settings)
            == ["~/.codex-t3", "~/.codex-secondary", "~/.codex-work"])
        #expect(SetupFolderSuggestions.suggestions(.claude, userHome: home, t3SettingsURL: settings)
            == ["~/.claude-alt", "~/.claude-work"])
        // No T3 file: home-folder names only.
        let missing = home.appendingPathComponent("none.json")
        #expect(SetupFolderSuggestions.suggestions(.claude, userHome: home, t3SettingsURL: missing) == ["~/.claude-alt", "~/.claude-work"])
        #expect(SetupFolderSuggestions.primaryFound(.codex, userHome: home))
        try manager.removeItem(at: home.appendingPathComponent(".claude"))
        #expect(!SetupFolderSuggestions.primaryFound(.claude, userHome: home))
    }
}
