import AppKit
import Testing
@testable import Vigil

@MainActor
@Suite("Panel arrow")
struct PanelArrowTests {
    /// Fails if a macOS update drops the private property.
    @Test("The panel popover hides its arrow")
    func hidden() {
        let popover = NSPopover()
        AppDelegate.hideArrow(of: popover)
        #expect(popover.value(forKey: "shouldHideAnchor") as? Bool == true)
    }
}
