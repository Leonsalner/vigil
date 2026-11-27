import SwiftUI
import Testing
@testable import Vigil

@MainActor
@Suite("Setup Forge artwork and layout (SU1)")
struct SetupArtworkTests {
    @Test("Forge Bézier paths match canonical icon coordinates and fit inside the viewBox")
    func forgePathsMatchCanonicalGeometry() {
        let outer = SetupForgeGeometry.outerCanonicalPath()
        let bright = SetupForgeGeometry.brightPlaneCanonicalPath()
        let lower = SetupForgeGeometry.lowerPlaneCanonicalPath()
        let seam = SetupForgeGeometry.seamCanonicalPath()

        #expect(!outer.isEmpty && !bright.isEmpty && !lower.isEmpty && !seam.isEmpty)
        let viewBox = SetupForgeGeometry.viewBox
        #expect(viewBox.contains(outer.boundingRect))
        #expect(viewBox.contains(bright.boundingRect))
        #expect(viewBox.contains(lower.boundingRect))
        #expect(viewBox.contains(seam.boundingRect))

        // Apex in scripts/generate-icon.swift is (447, 798) in CG -> (447, 226) in SwiftUI.
        #expect(abs(outer.boundingRect.minY - 226) < 0.5)
        #expect(abs(bright.boundingRect.minY - 226) < 0.5)
        // Lower plane sits below the middle fold (y >= 483).
        #expect(lower.boundingRect.minY >= 482.5)
        // Interior planes stay inside the outer silhouette bounds.
        #expect(outer.boundingRect.insetBy(dx: -1, dy: -1).contains(bright.boundingRect))
        #expect(outer.boundingRect.insetBy(dx: -1, dy: -1).contains(lower.boundingRect))
    }

    @Test("Light and dark palettes match scripts/generate-icon.swift")
    func palettesMatchIconScript() {
        #expect(SetupForgePalette.forScheme(.light) == .light)
        #expect(SetupForgePalette.forScheme(.dark) == .dark)
        #expect(SetupForgePalette.light.flameTopHex == 0xFFB238)
        #expect(SetupForgePalette.light.flameBottomHex == 0xF17A18)
        #expect(SetupForgePalette.light.highlightHex == 0xFFD16E)
        #expect(SetupForgePalette.light.facetHex == 0xDD6414)
        #expect(SetupForgePalette.dark.flameTopHex == 0xFFD17B)
        #expect(SetupForgePalette.dark.flameBottomHex == 0xFFAA42)
        #expect(SetupForgePalette.dark.highlightHex == 0xFFE1A0)
        #expect(SetupForgePalette.dark.facetHex == 0xED8D32)
    }

    @Test("Every ornament pose stays strictly inside the 480 × 440 window and clears header copy")
    func ornamentBoundsInsideWindow() {
        let body = SetupOrnamentLayout.bodyBounds
        #expect(body.width == SetupWindowController.size.width)
        #expect(body.height < SetupWindowController.size.height)

        for page in SetupFlow.Page.allCases {
            let flame = SetupOrnamentLayout.flameFrame(for: page)
            #expect(body.contains(flame), "Flame out of bounds on \(page): \(flame)")
            #expect(SetupOrnamentLayout.isMonochrome(for: page) == (page == .done))
        }

        // Welcome copy starts strictly below the hero flame.
        #expect(SetupOrnamentLayout.welcomeCopyTopPadding > SetupOrnamentLayout.welcomeFlameFrame.maxY)

        // Working header text ends before the compact corner flame.
        let workingTextMaxX = body.width - SetupOrnamentLayout.headerTrailingClearance(for: .accounts)
        #expect(workingTextMaxX + 12 <= SetupOrnamentLayout.workingFlameFrame.minX)

        // Done menu bar strip sits inside the window, holds the docked flame, and clears the header text.
        let doneStrip = SetupOrnamentLayout.doneMenuBarFrame
        #expect(body.contains(doneStrip))
        #expect(doneStrip.contains(SetupOrnamentLayout.doneFlameFrame))
        let doneTextMaxX = body.width - SetupOrnamentLayout.headerTrailingClearance(for: .done)
        #expect(doneTextMaxX + 12 <= doneStrip.minX)
    }

    @Test("SetupForgeOrnament renders across Welcome, Working, and Done in light and dark modes")
    func ornamentRenders() throws {
        let motion = SetupMotionController()
        for page in [SetupFlow.Page.welcome, .accounts, .done] {
            for dark in [false, true] {
                let view = SetupForgeOrnament(page: page, motion: motion, reduceMotion: true)
                    .frame(width: SetupOrnamentLayout.bodyBounds.width, height: SetupOrnamentLayout.bodyBounds.height)
                    .environment(\.colorScheme, dark ? .dark : .light)
                let renderer = ImageRenderer(content: view)
                let image = try #require(renderer.nsImage)
                #expect(image.size == SetupOrnamentLayout.bodyBounds.size)
            }
        }
    }
}
