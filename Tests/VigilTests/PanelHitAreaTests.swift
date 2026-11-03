import Foundation
import Testing
@testable import Vigil

@Suite("Panel hit areas (B47)")
@MainActor
struct PanelHitAreaTests {
    @Test("Rows outset 6×4 with a 6pt radius; controls get at least 28×28")
    func shapes() {
        #expect(PanelHoverStyle.rowOutset == CGSize(width: 6, height: 4))
        #expect(PanelHoverStyle.cornerRadius == 6)
        #expect(PanelHoverStyle.controlMinSize == 28)
        #expect(PanelHoverStyle.row().shape == .row(outset: PanelHoverStyle.rowOutset))
        #expect(PanelHoverStyle.control().shape == .control)
        // The headline highlight and the Awake row stay apart; thread rows keep their height.
        #expect(PanelView.headlineOutset.height < PanelView.awakeGap)
        #expect(PanelView.threadRowHeight == 40)
    }

    @Test("Hover 8%, press 12%; a held control stays pressed; disabled shows nothing")
    func fills() {
        #expect(PanelMotion.hoverFill == 0.08 && PanelMotion.pressFill > PanelMotion.hoverFill)
        #expect(PanelHoverStyle.fill(enabled: true, pressed: false, held: false, hovering: false) == 0)
        #expect(PanelHoverStyle.fill(enabled: true, pressed: false, held: false, hovering: true) == PanelMotion.hoverFill)
        #expect(PanelHoverStyle.fill(enabled: true, pressed: true, held: false, hovering: false) == PanelMotion.pressFill)
        #expect(PanelHoverStyle.fill(enabled: true, pressed: false, held: true, hovering: false) == PanelMotion.pressFill)
        #expect(PanelHoverStyle.fill(enabled: false, pressed: true, held: true, hovering: true) == 0)
    }

    @Test("A menu anchor is open only while its menu tracks; with no view nothing opens")
    func menuOpenState() {
        let anchor = MenuAnchor()
        #expect(!anchor.isOpen)
        var sawOpen = false
        anchor.tracking { sawOpen = anchor.isOpen }
        #expect(sawOpen && !anchor.isOpen)
        anchor.popUp([], aligned: .leading)
        #expect(!anchor.isOpen)
    }

    @Test("A notification click opens now, waits for a close in progress, and yields to Settings")
    func notificationOpen() {
        var life = PopoverLifecycle()
        var plan = life.notificationOpen()
        #expect(plan == .now)
        life.willOpen()
        _ = life.didShow()
        plan = life.notificationOpen()
        #expect(plan == .now)
        life.didClose(press: 1)
        plan = life.notificationOpen()
        #expect(plan == .afterClose)
        let reopens = life.didFinishClose()
        #expect(reopens)
        plan = life.notificationOpen()
        #expect(plan == .now)
        life.requestSettings()
        plan = life.notificationOpen()
        #expect(plan == .ignore)
    }

    @Test("⌘R and the menu row start nothing when no account can refresh")
    func refreshIfAllowed() async {
        let probes = ProbeCount()
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: Date.init, probe: { _ in
            probes.increment(); throw CodexUsageError.cancelled
        }, homeCheck: { _ in false })
        let claude = ClaudeUsageStore(clock: { ContinuousClock().now }, probe: {
            probes.increment(); throw ClaudeUsageError.cancelled
        }, setupCheck: { .init(configExists: false, executableExists: false) })
        #expect(!UsageRefresh.canRefresh(codex: codex, claude: [claude]))
        #expect(!UsageRefresh.refreshIfAllowed(codex: codex, claude: [claude]))
        // A refresh sets its busy state before its probe task is created, so this is checked
        // without waiting; the sleep then gives a wrongly created probe time to run.
        #expect(!UsageRefresh.isRefreshing(codex: codex, claude: [claude]))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(probes.value == 0)
    }
}

private final class ProbeCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
