import AppKit
import Testing
@testable import Vigil

@MainActor
@Suite("Panel popover interactions")
struct PanelPopoverInteractionTests {
    private final class SwallowedClosePopover: NSPopover {
        var panelShown = true
        var closeRequests = 0
        var directCloses = 0
        override var isShown: Bool { panelShown }
        override func performClose(_ sender: Any?) { closeRequests += 1 }
        override func close() { directCloses += 1; panelShown = false }
    }

    @Test("A keyboard toggle closes the panel when a detail popup swallows performClose")
    func shortcutClosesWithPopup() {
        let f = ClarityFixture()
        defer { f.stop() }
        let delegate = AppDelegate(store: f.threads, usageStore: f.codex, claudeUsageStore: f.claude,
                                   claude2UsageStore: f.settings.claude2Store)
        let popover = SwallowedClosePopover()
        delegate.popover = popover
        // Accessibility/keyboard activation has no mouse press, like the global shortcut.
        delegate.statusItemClicked(nil)
        #expect(popover.closeRequests == 1)
        #expect(popover.directCloses == 1 && !popover.isShown)
        #expect(!popover.animates)
    }
}
