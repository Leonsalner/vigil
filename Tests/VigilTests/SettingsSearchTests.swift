import AppKit
import SwiftUI
import Testing
@testable import Vigil

@MainActor
@Suite("Settings search")
struct SettingsSearchTests {
    @Test("Matches need every word; title-prefix matches rank first; blank finds nothing")
    func matching() {
        #expect(SettingsSearchIndex.matches("").isEmpty)
        #expect(SettingsSearchIndex.matches("   ").isEmpty)
        #expect(SettingsSearchIndex.matches("low battery").first?.title == "Low battery mode")
        #expect(SettingsSearchIndex.matches("LOW").first?.title == "Low battery mode")
        #expect(SettingsSearchIndex.matches("poll").map(\.title).contains("Check agents every"))
        #expect(SettingsSearchIndex.matches("lid").map(\.title).contains("Keep awake with the lid closed"))
        #expect(SettingsSearchIndex.matches("battery xyzzy").isEmpty)
        let sleep = SettingsSearchIndex.matches("sleep").map(\.title)
        #expect(sleep.first == "Sleep when Vigil lets go with the lid closed")
        #expect(sleep.contains("Let the Mac sleep below"))
    }

    @Test("Entries are unique, and each anchor is a row Settings marks")
    func anchorsExist() throws {
        let entries = SettingsSearchIndex.all
        #expect(Set(entries.map(\.id)).count == entries.count)
        #expect(entries.allSatisfy { $0.anchor != nil })
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/Vigil/Views/SettingsView.swift"), encoding: .utf8)
        for anchor in Set(entries.compactMap(\.anchor)) {
            #expect(source.components(separatedBy: ".settingsAnchor(\"\(anchor)\")").count == 2, Comment(rawValue: anchor))
        }
    }

    @Test("Esc clears, then collapses; a pick selects the pane, collapses and lights the row briefly")
    func model() async throws {
        let search = SettingsSearch()
        search.jumpDelay = .zero
        search.highlightDuration = .milliseconds(50)
        var selected: [SettingsPane] = []
        search.selectPane = { selected.append($0) }
        search.open()
        #expect(search.isExpanded && search.focusRequest == 1)
        search.query = "low battery"
        #expect(search.isSearching)
        search.escape()
        #expect(search.isExpanded && search.query.isEmpty)
        search.escape()
        #expect(!search.isExpanded)

        search.open()
        search.query = "low battery"
        search.pickFirst()
        #expect(selected == [.keepAwake] && !search.isExpanded && !search.isSearching)
        let pending = try #require(search.pendingJump)
        #expect(search.takePendingJump(for: .general, token: pending.token) == nil)
        #expect(search.pendingJump == pending)
        #expect(search.takePendingJump(for: .keepAwake, token: pending.token + 1) == nil)
        #expect(search.takePendingJump(for: .keepAwake, token: pending.token) == pending)
        #expect(search.pendingJump == nil && search.highlight?.entry.anchor == "lowBatteryMode")
        #expect(await settle { search.highlight == nil })
    }

    @Test("\"/\" opens search from the Settings window; with ⌘ it does not")
    func slash() throws {
        let f = ClarityFixture()
        defer { f.stop() }
        let controller = SettingsWindowController(settings: f.settings, shortcut: f.shortcut, notificationAccess: f.notificationAccess,
                                                  setPolicy: { _ in }, presentWindow: { _ in })
        let window = try #require(controller.window)
        #expect(window.titlebarAccessoryViewControllers.count == 1)
        window.keyDown(with: try key("/", modifiers: .command))
        #expect(!controller.search.isExpanded)
        window.keyDown(with: try key("/"))
        #expect(controller.search.isExpanded)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        #expect(!controller.search.isExpanded)

        // A click on the magnifier toggles search even when the titlebar would claim it.
        let icon = try #require(window.titlebarAccessoryViewControllers.first?.view)
        let point = icon.convert(NSPoint(x: icon.bounds.midX, y: icon.bounds.midY), to: nil)
        func click() throws {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                             clickCount: 1, pressure: 1)))
        }
        try click()
        #expect(controller.search.isExpanded)
        try click()
        #expect(!controller.search.isExpanded)
    }

    @Test("Render the Settings toolbar and results (opt-in)",
          .enabled(if: ProcessInfo.processInfo.environment["VIGIL_RENDER_SEARCH"] == "1"))
    func render() async throws {
        let f = ClarityFixture()
        defer { f.stop() }
        let controller = SettingsWindowController(settings: f.settings, shortcut: f.shortcut, notificationAccess: f.notificationAccess,
                                                  setPolicy: { _ in }, presentWindow: { _ in })
        let window = try #require(controller.window)
        let accessory = try #require(window.titlebarAccessoryViewControllers.first)
        window.removeTitlebarAccessoryViewController(at: 0)
        try await Task.sleep(for: .milliseconds(100))
        try snapshot(window, "search-baseline")
        window.addTitlebarAccessoryViewController(accessory)
        try await Task.sleep(for: .milliseconds(100))
        try snapshot(window, "search-collapsed")
        controller.search.open()
        try await Task.sleep(for: .milliseconds(400))
        try snapshot(window, "search-expanded")
        controller.search.query = "battery"
        try await Task.sleep(for: .milliseconds(400))
        try snapshot(window, "search-results")
        controller.search.pickFirst()
        try await Task.sleep(for: .milliseconds(700))
        try snapshot(window, "search-jump")
        let devin = try #require(SettingsSearchIndex.all.first { $0.anchor == "devinAccount" })
        controller.search.pick(devin)
        try await Task.sleep(for: .milliseconds(700))
        #expect(controller.search.highlight?.entry == devin)
        try snapshot(window, "search-account-jump")
    }

    private func settle(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    private func key(_ characters: String, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                      isARepeat: false, keyCode: 44))
    }

    private func snapshot(_ window: NSWindow, _ name: String) throws {
        let frameView = try #require(window.contentView?.superview)
        frameView.layoutSubtreeIfNeeded()
        frameView.displayIfNeeded()
        let bitmap = try #require(frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds))
        frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/settings-search")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(name + ".png"))
    }
}
