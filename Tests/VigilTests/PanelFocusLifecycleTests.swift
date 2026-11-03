import AppKit
import SwiftUI
import Testing
@testable import Vigil

@MainActor
@Suite("Panel focus lifecycle")
struct PanelFocusLifecycleTests {
    @Test("A close clears the panel window's current and initial first responders")
    func closeClearsNativeFocus() throws {
        let f = ClarityFixture()
        defer { f.stop() }
        let delegate = AppDelegate(store: f.threads, usageStore: f.codex, claudeUsageStore: f.claude,
                                   claude2UsageStore: f.settings.claude2Store)
        let host = NSViewController()
        host.view = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 200))
        let window = NSWindow(contentViewController: host)
        defer { window.contentViewController = nil }
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 100, height: 24))
        host.view.addSubview(field)
        window.initialFirstResponder = field
        #expect(window.makeFirstResponder(field))
        let oldResponder = try #require(window.firstResponder)
        #expect(oldResponder !== window)
        delegate.popover = NSPopover()
        delegate.popover.contentViewController = host
        delegate.popoverWillClose(Notification(name: NSPopover.willCloseNotification, object: delegate.popover))
        #expect(window.initialFirstResponder == nil)
        #expect(window.firstResponder !== oldResponder)
        #expect(!window.isVisible)
    }

    @Test("A mouse reopen clears a shortcut ring even when SwiftUI misses the hidden interval")
    func mouseReopenClearsRing() throws {
        let f = ClarityFixture()
        defer { f.stop() }
        let now = Date()
        let thread = ThreadSummary(threadId: "focus", title: "Focus fixture", projectId: "vigil", projectTitle: "Vigil",
            updatedAt: now, snoozedUntil: nil, isMuted: false, pendingApprovalCount: 0, pendingUserInputCount: 0,
            hasActionableProposedPlan: false, hasRunning: true, runningSince: now, hasUnknownTurnState: false,
            state: .working, observedStateSince: now, runtimeStatus: "running")
        f.threads.seedForPreview(threads: [thread], health: .ok(at: now))
        let presentation = PanelPresentation()
        let host = NSHostingView(rootView: PanelView(store: f.threads, usageStore: f.codex, claudeUsageStore: f.claude,
            settings: f.settings, presentation: presentation).environment(\.appearsActive, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func ringCount(_ node: NSView) -> Int {
            (node is PanelFocusRing.RingView ? 1 : 0) + node.subviews.reduce(0) { $0 + ringCount($1) }
        }
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
        }
        settle()
        #expect(ringCount(host) == 0)
        presentation.openedByShortcut = true
        presentation.isShown = true
        presentation.headlineFocusRequest += 1
        settle()
        #expect(ringCount(host) == 1)
        // No layout between these assignments: isShown stays true from SwiftUI's perspective.
        presentation.isShown = false
        presentation.openedByShortcut = false
        presentation.isShown = true
        settle()
        #expect(ringCount(host) == 0)
        // Even a late didShow request from the earlier shortcut must not refocus a mouse open.
        presentation.headlineFocusRequest += 1
        settle()
        #expect(ringCount(host) == 0)
        presentation.openedByShortcut = true
        presentation.headlineFocusRequest += 1
        settle()
        #expect(ringCount(host) == 1)
        presentation.openedByShortcut = false
        presentation.isShown = false
        settle()
        #expect(ringCount(host) == 0)
        #expect(!window.isVisible)
    }
}
