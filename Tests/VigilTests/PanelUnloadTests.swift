import AppKit
import Testing
@testable import Vigil

@MainActor
@Suite("Panel unload")
struct PanelUnloadTests {
    @Test("A closed panel holds no view; reopening sizes it at once and reveals a pending row")
    func unloadsWhileClosed() {
        let f = ClarityFixture()
        defer { f.stop() }
        let now = Date()
        let thread = ThreadSummary(threadId: "waiting", title: "Waiting fixture", projectId: "vigil", projectTitle: "Vigil",
            updatedAt: now, snoozedUntil: nil, isMuted: false, pendingApprovalCount: 1, pendingUserInputCount: 0,
            hasActionableProposedPlan: false, hasRunning: false, runningSince: nil, hasUnknownTurnState: false,
            state: .waiting, observedStateSince: now, runtimeStatus: "running")
        f.threads.seedForPreview(threads: [thread], health: .ok(at: now))
        let delegate = AppDelegate(store: f.threads, usageStore: f.codex, claudeUsageStore: f.claude,
                                   claude2UsageStore: f.settings.claude2Store)
        let popover = NSPopover()
        delegate.popover = popover
        delegate.makePanel = {
            PanelView(store: f.threads, usageStore: f.codex, claudeUsageStore: f.claude, settings: f.settings,
                      presentation: delegate.presentation,
                      onSizeChange: { PanelMotion.resize(popover, to: $0, animated: $1) })
        }
        func close() {
            delegate.popoverWillClose(Notification(name: NSPopover.willCloseNotification, object: popover))
            delegate.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: popover))
        }

        delegate.installPanel()
        let collapsed = popover.contentSize
        #expect(collapsed.width == PanelView.width && collapsed.height > 100)
        delegate.presentation.showsCustomHold = true
        close()
        #expect(popover.contentViewController == nil)
        #expect(!delegate.presentation.showsCustomHold)

        delegate.presentation.focusGroupID = thread.threadId
        delegate.installPanel()
        #expect(delegate.presentation.focusGroupID == nil)
        #expect(popover.contentSize.height >= collapsed.height + PanelView.threadRowHeight)
        close()

        delegate.installPanel()
        #expect(popover.contentSize == collapsed)
        delegate.presentation.showsCustomHold = false
        close()
        delegate.presentation.showsCustomHold = true
        delegate.installPanel()
        #expect(popover.contentSize.height > collapsed.height + 40)
        close()
    }
}
