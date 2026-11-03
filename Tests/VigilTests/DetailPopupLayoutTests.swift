import AppKit
import SwiftUI
import Testing
@testable import Vigil

@MainActor
@Suite("Detail popup layout")
struct DetailPopupLayoutTests {
    @Test("The controller's fixed-size content stays top-pinned in a growing or shrinking host")
    func headerDuringResize() throws {
        let owner = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 400),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        let anchor = try #require(owner.contentView)
        let controller = DetailPopupController()
        controller.showPopover = { _, _ in }
        defer { controller.close() }
        let content = VStack(spacing: 0) {
            Color.black.frame(height: 10)
            Color.white.frame(height: 190)
        }.frame(width: 280)
        controller.update(presented: true, content: AnyView(content), anchor: anchor, animates: true)
        let host = try #require(controller.popover.contentViewController?.view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        // Sample both sides of the ideal height, including every intermediate growth step.
        for height: CGFloat in [100, 125, 150, 175, 200, 250, 225, 200, 175, 150, 125, 100] {
            host.frame = NSRect(x: 0, y: 0, width: 280, height: height)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let firstInk = (0..<bitmap.pixelsHigh).first { y in
                guard let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.usingColorSpace(.sRGB) else { return false }
                return color.alphaComponent > 0.5 && color.redComponent < 0.1
            }
            #expect(firstInk == 0, "Header shifted at host height \(height): \(String(describing: firstInk))")
        }
        #expect(!owner.isVisible && !window.isVisible)
    }
}
