#if DEBUG
import AppKit
import Darwin
import SwiftUI
import Testing
@testable import Vigil

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["VIGIL_PANEL_BENCH"] == "1"))
func panelClockBenchmark() async throws {
    let store = PreviewFixtures.threadStore(Array(PreviewFixtures.workingThreads.prefix(1)))
    let panel = PreviewFixtures.panel(store, PreviewFixtures.codexStore(.mockup),
                                      PreviewFixtures.claudeStore(.withModels), maxHeight: 720)
    panel.presentation.isShown = true
    let host = NSHostingController(rootView: panel)
    host.sizingOptions = []
    let window = NSWindow(contentViewController: host)
    window.setContentSize(CGSize(width: PanelView.width, height: 720))
    try await Task.sleep(for: .milliseconds(500))
    var ticks = 0
    store.showsRelativeTimes = { ticks += 1; return true }
    for _ in 0..<3 {
        let initial = ticks
        let start = clock()
        for _ in 0..<20 {
            try await Task.sleep(for: .seconds(1))
            window.layoutIfNeeded()
        }
        let count = ticks - initial
        #expect((19...22).contains(count))
        print("Panel benchmark: \(count) ticks CPU ms=\(Double(clock() - start) * 1000 / Double(CLOCKS_PER_SEC))")
    }
}
#endif
