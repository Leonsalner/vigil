import AppKit
import Testing
@testable import Vigil

@MainActor
@Suite("Settings window")
struct SettingsWindowTests {
    @Test("Regular precedes presentation, resign-key retains policy, close restores accessory, reopen repeats")
    func policyOrdering() throws {
        let f = ClarityFixture()
        defer { f.stop() }
        var events: [String] = []
        let controller = SettingsWindowController(settings: f.settings, shortcut: f.shortcut, notificationAccess: f.notificationAccess,
            setPolicy: { events.append($0 == .regular ? "regular" : "accessory") },
            presentWindow: { _ in events.append("present") })
        let window = try #require(controller.window)
        #expect(!window.isVisible)
        controller.show()
        f.shortcut.beginRecording()
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
        #expect(!f.shortcut.isRecording && events == ["regular", "present"])
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        controller.show()
        #expect(events == ["regular", "present", "accessory", "regular", "present"])
        #expect(!window.isVisible)
        controller.cancelRecording()
    }

    @Test("Fixed size per tab, not resizable; a tab switch stops recording; reopening keeps the last tab")
    func tabs() throws {
        let f = ClarityFixture()
        defer { f.stop() }
        let controller = SettingsWindowController(settings: f.settings, shortcut: f.shortcut, notificationAccess: f.notificationAccess,
            setPolicy: { _ in }, presentWindow: { _ in })
        let window = try #require(controller.window)
        #expect(!window.styleMask.contains(.resizable))
        #expect(window.contentRect(forFrameRect: window.frame).size == SettingsPane.general.size)
        for pane in SettingsPane.allCases.reversed() {
            let top = window.frame.maxY
            f.shortcut.beginRecording()
            controller.select(pane)
            #expect(!f.shortcut.isRecording)
            #expect(controller.selectedPane == pane && window.title == pane.rawValue)
            #expect(window.contentRect(forFrameRect: window.frame).size == pane.size)
            #expect(window.frame.maxY == top)
        }
        controller.select(.keepAwake)
        controller.show()
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        controller.show()
        #expect(controller.selectedPane == .keepAwake)
    }

    @Test("Accounts switches never resize the fixed pane")
    func accountsFixed() throws {
        let f = ClarityFixture()
        defer { f.stop() }
        let controller = SettingsWindowController(settings: f.settings, shortcut: f.shortcut, notificationAccess: f.notificationAccess,
            setPolicy: { _ in }, presentWindow: { _ in })
        let window = try #require(controller.window)
        controller.select(.accounts)
        for enabled in [false, true] {
            for account in AccountRef.allCases { f.settings.setEnabled(enabled, for: account) }
            window.layoutIfNeeded()
            #expect(window.contentRect(forFrameRect: window.frame).size == SettingsPane.accounts.size)
        }
        controller.select(.general)
        controller.select(.accounts)
        #expect(window.contentRect(forFrameRect: window.frame).size == SettingsPane.accounts.size)
    }

    @Test("Tab switch: frame and fade run together and fast; Reduce Motion or a hidden window is instant")
    func switchMotion() {
        #expect(SettingsTabViewController.resizeDuration == 0.2)
        #expect(SettingsTabViewController.fadeDuration == 0.15)
        #expect(SettingsTabViewController.fadeDuration <= SettingsTabViewController.resizeDuration)
        #expect(SettingsTabViewController.animates(windowVisible: true, reduceMotion: false))
        #expect(!SettingsTabViewController.animates(windowVisible: true, reduceMotion: true))
        #expect(!SettingsTabViewController.animates(windowVisible: false, reduceMotion: false))
        #expect(!SettingsTabViewController.animates(windowVisible: false, reduceMotion: true))
    }
}
