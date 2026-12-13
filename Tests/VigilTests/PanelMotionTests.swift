import Foundation
import AppKit
import SwiftUI
import Testing
@testable import Vigil

@Suite("Panel motion gating")
struct PanelMotionTests {
    @MainActor
    @Test("Refresh eligibility updates on the shared clock without a store change")
    func cooldownClock() async throws {
        let clockStore = ThreadStore(database: T3Database(databasePath: "/dev/null/panel-clock"),
                                     batteryMonitor: BatteryMonitor(reader: { nil }))
        var eligible = false
        let host = NSHostingView(rootView: CooldownAware {
            Color.clear.frame(width: eligible ? 80 : 40, height: 20)
        }.environment(clockStore.relativeTime))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        #expect(host.fittingSize.width == 40)
        eligible = true
        clockStore.relativeTimeTick()
        // Observation schedules the view update for the next run-loop pass.
        for _ in 0..<20 where host.fittingSize.width == 40 {
            try await Task.sleep(for: .milliseconds(10))
            window.layoutIfNeeded()
        }
        #expect(host.fittingSize.width == 80)
    }

    @MainActor
    @Test("Sleep row reveal reserves only its visible height and keeps following rows outside it")
    func rowRevealHeight() {
        for height: CGFloat in [14, 28, 120, 600, 1200] {
            for progress: CGFloat in [0, 0.25, 0.5, 0.75, 1] {
                let view = NSHostingView(rootView: VStack(spacing: 0) {
                    Color.clear.frame(width: 200, height: height)
                        .modifier(PanelRowReveal(progress: progress))
                    Color.clear.frame(width: 200, height: 20)
                })
                // NSHostingView rounds its fitting size to whole points.
                #expect(abs(view.fittingSize.height - (height * progress + 20)) <= 0.5)
            }
        }
    }

    @MainActor
    @Test("Shortcut focus ring draws in a key, active window and nowhere else")
    func shortcutRingInKeyWindow() {
        func ringCount(visible: Bool, active: Bool) -> Int {
            // A key window in the active app reports appearsActive (controlActiveState `.key`).
            let view = NSHostingView(rootView: ShortcutFocusRing(visible: visible)
                .frame(width: 100, height: 30)
                .environment(\.appearsActive, active))
            view.frame = NSRect(x: 0, y: 0, width: 100, height: 30)
            view.layoutSubtreeIfNeeded()
            func count(_ node: NSView) -> Int {
                (node is PanelFocusRing.RingView ? 1 : 0) + node.subviews.reduce(0) { $0 + count($1) }
            }
            return count(view)
        }
        #expect(ringCount(visible: true, active: true) == 1)
        #expect(ringCount(visible: true, active: false) == 0)
        #expect(ringCount(visible: false, active: true) == 0)
    }

    private let before = AcceptedValue(identity: "codex/fiveHour", value: 40)

    @Test("A fresh change of the same value animates while the panel is shown")
    func realChange() {
        let after = AcceptedValue(identity: "codex/fiveHour", value: 47)
        #expect(AcceptedValue.animates(from: before, to: after, motionEnabled: true))
    }

    @Test("Hidden panel or Reduce Motion: immediate")
    func motionDisabled() {
        let after = AcceptedValue(identity: "codex/fiveHour", value: 47)
        #expect(!AcceptedValue.animates(from: before, to: after, motionEnabled: false))
    }

    @Test("An unchanged poll does not animate")
    func unchanged() {
        #expect(!AcceptedValue.animates(from: before, to: before, motionEnabled: true))
    }

    @Test("Entering stale or retained values does not animate")
    func staleEntry() {
        let stale = AcceptedValue(identity: "codex/fiveHour", value: 47, isFresh: false)
        #expect(!AcceptedValue.animates(from: before, to: stale, motionEnabled: true))
    }

    @Test("An account or window swap is a replacement, not a change")
    func identitySwap() {
        let other = AcceptedValue(identity: "codex2/fiveHour", value: 47)
        #expect(!AcceptedValue.animates(from: before, to: other, motionEnabled: true))
    }

    @Test("Popup panes cross-fade together on the popup's resize curve")
    func paneSequence() {
        #expect(PanelMotion.paneFade(reduceMotion: false) == .easeInOut(duration: PanelMotion.revealDuration))
        #expect(PanelMotion.paneFade(reduceMotion: true) == .easeInOut(duration: 0.08))
    }

    @MainActor
    @Test("The panel reports one target per disclosure, with no per-frame window sizing")
    func customRowSizeTargets() async throws {
        let f = ClarityFixture()
        defer { f.stop() }
        let presentation = PanelPresentation()
        var sizes: [CGSize] = []
        var animations: [Bool] = []
        let host = NSHostingController(rootView: PanelView(
            store: f.threads, usageStore: f.codex, claudeUsageStore: f.claude, settings: f.settings,
            presentation: presentation, onSizeChange: { size, animated in
                sizes.append(size)
                animations.append(animated)
            }))
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        func settle() async throws {
            for _ in 0..<12 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        try await settle()
        #expect(!sizes.isEmpty && animations.allSatisfy { !$0 }, "Hidden-panel sizing is immediate")
        // Showing changes the panel's own lines; settle that before the disclosure.
        presentation.isShown = true
        try await settle()
        let closed = try #require(sizes.last)
        sizes = []
        animations = []
        withAnimation(PanelMotion.reveal) {
            presentation.showsCustomHold = true
        }
        try await settle()
        #expect(sizes.count == 1, "Intermediate sizes would restart AppKit's resize: \(sizes)")
        #expect(try #require(sizes.last).height > closed.height + 40)
        #expect(animations == [true])
        sizes = []
        animations = []
        withAnimation(PanelMotion.reveal) { presentation.showsCustomHold = false }
        try await settle()
        #expect(sizes == [closed])
        #expect(animations == [true])
        #expect(host.sizingOptions.isEmpty)
    }

    @MainActor
    @Test("The sleep row reports its collapsed target without per-frame preferred-size changes")
    func sleepRowSizeTarget() {
        let f = ClarityFixture()
        defer { f.stop() }
        let sleep = FakeReleaseSleep()
        sleep.controller.requestAgentSleep(.init(.whenDone(threadID: "t"), title: "Fix tests"), now: Date())
        let host = NSHostingController(rootView: AgentSleepRow(store: f.threads, releaseSleep: sleep.controller)
            .frame(width: 300)
            .environment(\.panelValueMotion, true))
        host.sizingOptions = .preferredContentSize
        let window = NSWindow(contentViewController: host)
        func height() -> CGFloat { window.layoutIfNeeded(); return host.preferredContentSize.height }
        let open = height()
        #expect(open > 10)
        sleep.controller.cancelAgentSleep("panel")
        #expect(height() < 0.5)
    }

    @MainActor
    @Test("The thread list's scroll container follows its rows' reveal up to the cap, then scrolls")
    func threadListGrowsIntoScroll() {
        // 200 pt of rows plus 120 pt of agent rows rolling in, under a 246 pt cap.
        func height(_ progress: CGFloat) -> CGFloat {
            let host = NSHostingController(rootView: PanelView.cappedScroll(VStack(spacing: 0) {
                Color.clear.frame(height: 200)
                Color.clear.frame(height: 120).modifier(PanelRowReveal(progress: progress))
            }, maxHeight: 246).frame(width: 380))
            host.sizingOptions = .preferredContentSize
            let window = NSWindow(contentViewController: host)
            window.layoutIfNeeded()
            return host.preferredContentSize.height
        }
        #expect(abs(height(0) - 200) <= 0.5)
        // Mid-reveal it is between, not already at the cap, so the panel edge moves with it.
        #expect(abs(height(0.25) - 230) <= 0.5)
        #expect(abs(height(1) - 246) <= 0.5)
    }

    private struct ThreadRevealProbe: View {
        @ObservedObject var presentation: PanelPresentation
        let opensList: Bool
        let revealHeight: CGFloat
        let report: (CGFloat) -> Void

        var body: some View {
            PanelView.cappedScroll(VStack(spacing: 0) {
                Color.clear.frame(height: 200)
                Color.clear.frame(height: revealHeight)
                    .modifier(PanelRowReveal(progress: opensList || presentation.showsCustomHold ? 1 : 0))
            }, maxHeight: 246)
            .modifier(PanelRowReveal(progress: !opensList || presentation.showsCustomHold ? 1 : 0, fades: false))
            .frame(width: 380)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { report($0) }
        }
    }

    @MainActor
    @Test("Small and tall disclosures report endpoints only, including the scrolling cap",
          arguments: [true, false], [CGFloat(40), 120, 1200])
    func threadDisclosureTargets(opensList: Bool, revealHeight: CGFloat) async throws {
        let presentation = PanelPresentation()
        var heights: [CGFloat] = []
        let host = NSHostingController(rootView: ThreadRevealProbe(
            presentation: presentation, opensList: opensList, revealHeight: revealHeight,
            report: { heights.append($0) }))
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        func settle() async throws {
            for _ in 0..<12 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        try await settle()
        #expect(heights.last == (opensList ? 0 : 200))
        heights = []
        withAnimation(PanelMotion.reveal) { presentation.showsCustomHold = true }
        try await settle()
        #expect(heights == [min(200 + revealHeight, 246)])
        heights = []
        withAnimation(PanelMotion.reveal) { presentation.showsCustomHold = false }
        try await settle()
        #expect(heights == [opensList ? 0 : 200])
    }

    @MainActor
    private final class SizingPopover: NSPopover {
        var writes: [(CGSize, TimeInterval, Bool)] = []
        var timing: CAMediaTimingFunction?
        override var contentSize: NSSize {
            didSet {
                let context = NSAnimationContext.current
                writes.append((contentSize, context.duration, context.allowsImplicitAnimation))
                timing = context.timingFunction
            }
        }
    }

    /// The cubic's progress at time fraction `x`, by bisection on its x(s).
    private func bezier(_ c: (Float, Float, Float, Float), at x: Double) -> Double {
        let (x1, y1, x2, y2) = (Double(c.0), Double(c.1), Double(c.2), Double(c.3))
        func point(_ s: Double, _ a: Double, _ b: Double) -> Double { 3 * (1 - s) * (1 - s) * s * a + 3 * (1 - s) * s * s * b + s * s * s }
        var lo = 0.0, hi = 1.0
        for _ in 0..<60 { let s = (lo + hi) / 2; if point(s, x1, x2) < x { lo = s } else { hi = s } }
        return point((lo + hi) / 2, y1, y2)
    }

    @MainActor
    @Test("Rows and the popover edge agree in points for small and tall reveals in both directions")
    func edgeCurveTracksReveal() throws {
        let c = PanelMotion.edgeControlPoints
        // Tie the numeric check to the actual SwiftUI animation, not a substitute spring model.
        try #require(PanelMotion.reveal == .timingCurve(
            Double(c.0), Double(c.1), Double(c.2), Double(c.3), duration: PanelMotion.revealDuration))
        let rows = UnitCurve.bezier(startControlPoint: .init(x: Double(c.0), y: Double(c.1)),
                                    endControlPoint: .init(x: Double(c.2), y: Double(c.3)))
        let popover = SizingPopover()
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 200))
        popover.contentViewController = controller
        for height in [14.0, 40, 120, 246, 600, 1200] {
            for expanding in [true, false] {
                PanelMotion.resize(popover, to: CGSize(width: 380, height: 200 + (expanding ? height : 0)), animated: true)
                let timing = try #require(popover.timing)
                var first: [Float] = [0, 0], second: [Float] = [0, 0]
                timing.getControlPoint(at: 1, values: &first)
                timing.getControlPoint(at: 2, values: &second)
                let edge = (first[0], first[1], second[0], second[1])
                let duration = try #require(popover.writes.last?.1)
                let worst = (0...100).map { step -> Double in
                    let time = Double(step) / 100 * PanelMotion.revealDuration
                    let rowProgress = rows.value(at: time / PanelMotion.revealDuration)
                    let edgeProgress = bezier(edge, at: time / duration)
                    let rowHeight = height * (expanding ? rowProgress : 1 - rowProgress)
                    let edgeHeight = height * (expanding ? edgeProgress : 1 - edgeProgress)
                    return abs(rowHeight - edgeHeight)
                }.max() ?? .infinity
                #expect(worst < 0.1, "\(height) pt reveal, expanding=\(expanding): \(worst) pt mismatch")
            }
        }
    }

    @MainActor
    @Test("AppKit receives one size assignment with the reveal duration, or zero duration for instant changes")
    func popoverResizeTargets() {
        let popover = SizingPopover()
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 200))
        popover.contentViewController = controller
        popover.writes = []
        let expanded = CGSize(width: 380, height: 320)
        PanelMotion.resize(popover, to: expanded, animated: true)
        PanelMotion.resize(popover, to: expanded, animated: true)
        #expect(popover.writes.count == 1)
        #expect(popover.writes.last?.0 == expanded)
        #expect(popover.writes.last?.1 == PanelMotion.revealDuration)
        #expect(popover.writes.last?.2 == true)
        var points: [Float] = [0, 0]
        popover.timing?.getControlPoint(at: 1, values: &points)
        #expect(points == [PanelMotion.edgeControlPoints.0, PanelMotion.edgeControlPoints.1])
        let collapsed = CGSize(width: 380, height: 200)
        PanelMotion.resize(popover, to: collapsed, animated: false)
        #expect(popover.writes.count == 2)
        #expect(popover.writes.last?.0 == collapsed)
        #expect(popover.writes.last?.1 == 0)
        #expect(popover.writes.last?.2 == false)
    }
}
