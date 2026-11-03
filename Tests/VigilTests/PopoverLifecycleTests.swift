import AppKit
import Foundation
import Testing
@testable import Vigil

@Suite("Popover lifecycle")
struct PopoverLifecycleTests {
    @Test("Shortcut focus is one-shot and does not carry into other opens")
    func shortcutFocus() {
        var life = PopoverLifecycle()
        life.willOpen(viaShortcut: true)
        _ = life.didShow()
        let taken1 = life.takeHeadlineFocus()
        #expect(taken1)
        let taken2 = life.takeHeadlineFocus()
        #expect(!taken2)
        life.willOpen()
        let taken3 = life.takeHeadlineFocus()
        #expect(!taken3)
        life.willOpen(viaShortcut: true)
        life.didClose(press: 1)
        let taken4 = life.takeHeadlineFocus()
        #expect(!taken4)
        life.willOpen(viaShortcut: true)
        _ = life.notificationOpen()
        let taken5 = life.takeHeadlineFocus()
        #expect(!taken5)
        life.willOpen(viaShortcut: true)
        _ = life.plan(for: .primary, panelShown: true, mouse: true, press: 2)
        let taken6 = life.takeHeadlineFocus()
        #expect(!taken6)
        life.willOpen(viaShortcut: true)
        life.invalidate()
        let taken7 = life.takeHeadlineFocus()
        #expect(!taken7)
    }

    @Test("A shortcut reopen remembers its source; a notification replaces it")
    func shortcutDeferredFocus() {
        var life = PopoverLifecycle()
        life.didClose(press: 1)
        _ = life.plan(for: .primary, panelShown: false, mouse: false, press: 1)
        let taken8 = life.didFinishClose()
        #expect(taken8)
        life.willOpen(viaShortcut: life.reopenViaShortcut)
        let taken9 = life.takeHeadlineFocus()
        #expect(taken9)
        life.didClose(press: 2)
        _ = life.plan(for: .primary, panelShown: false, mouse: false, press: 2)
        _ = life.notificationOpen()
        #expect(!life.reopenViaShortcut)
    }

    @Test("Only mouse-down toggles; release and a held press have no second action")
    func actionMask() {
        #expect(StatusItemClick.actionEvents.contains(.leftMouseDown))
        #expect(StatusItemClick.actionEvents.contains(.rightMouseUp))
        #expect(!StatusItemClick.actionEvents.contains(.leftMouseUp))
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: .control,
                                      timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        #expect(StatusItemClick(event) == .secondary)
    }

    @Test("An equal-count closing action never reopens or refreshes in either completion order",
          arguments: [false, true])
    func closingPress(closeFinishesFirst: Bool) {
        var life = PopoverLifecycle()
        life.willOpen()
        let firstRefresh = life.didShow()
        #expect(firstRefresh)
        life.didClose(press: 100)
        let closedGeneration = life.generation
        if closeFinishesFirst {
            let reopen = life.didFinishClose()
            #expect(!reopen)
        }
        let action = life.plan(for: .primary, panelShown: false, mouse: true, press: 100)
        #expect(action == nil)
        if !closeFinishesFirst {
            let reopen = life.didFinishClose()
            #expect(!reopen)
        }
        #expect(life.generation == closedGeneration)
        let secondRefresh = life.didShow()
        #expect(!secondRefresh)
    }

    @Test("A status press with a child popup open closes without reopening, even if the close starts after mouse-up")
    func statusPressWithChildPopup() {
        var life = PopoverLifecycle()
        life.willOpen()
        _ = life.didShow()
        life.noteStatusPress(press: 7)
        let mouseUp = life.plan(for: .primary, panelShown: true, mouse: true, press: 7)
        #expect(mouseUp == nil)
        life.didClose(press: 7) // the panel's close begins late
        let reopen = life.didFinishClose()
        #expect(!reopen)
        let next = life.plan(for: .primary, panelShown: false, mouse: true, press: 8)
        #expect(next == StatusItemClick.Plan(openPanel: true))
        // The hotkey and keyboard activation never consume a recorded press.
        life.noteStatusPress(press: 9)
        let key = life.plan(for: .primary, panelShown: false, mouse: false, press: 9)
        #expect(key == StatusItemClick.Plan(openPanel: true))
    }

    @Test("An open starts its refresh once, at didShow")
    func refreshOnceAtDidShow() {
        var life = PopoverLifecycle()
        life.willOpen()
        let started = life.didShow()
        #expect(started)
        let startedAgain = life.didShow()
        #expect(!startedAgain)
        #expect(life.isShown)
    }

    @Test("A close before didShow cancels that open's refresh")
    func closeBeforeShow() {
        var life = PopoverLifecycle()
        life.willOpen()
        life.didClose(press: 100)
        let started = life.didShow()
        #expect(!started)
    }

    @Test("Rapid open, close, reopen: one refresh for the completed opening")
    func rapidReopen() {
        var life = PopoverLifecycle()
        let first = life.willOpen()
        life.didClose(press: 100)
        let second = life.willOpen()
        #expect(second > first)
        let started = life.didShow()
        #expect(started)
        // A late didShow from the abandoned presentation cannot start another refresh.
        let startedAgain = life.didShow()
        #expect(!startedAgain)
    }

    @Test("The right-click handoff and termination drop a pending refresh")
    func invalidation() {
        var life = PopoverLifecycle()
        life.willOpen()
        life.invalidate()
        let started = life.didShow()
        #expect(!started)
    }

    @Test("The press that closed the panel does not reopen it")
    func swallowsClosingPress() {
        var life = PopoverLifecycle()
        life.willOpen()
        _ = life.didShow()
        life.didClose(press: 100)
        let action = life.plan(for: .primary, panelShown: false, mouse: true, press: 100)
        #expect(action == nil)
        let next = life.plan(for: .primary, panelShown: false, mouse: true, press: 101)
        #expect(next == nil) // A new click waits for close completion.
        let reopen = life.didFinishClose()
        #expect(reopen)
    }

    @Test("A press that closed the panel never reopens it, however often it is delivered (B51 K1)")
    func closingPressDeliveredAgain() {
        var life = PopoverLifecycle()
        life.willOpen()
        _ = life.didShow()
        life.noteStatusPress(press: 100) // mouse-down monitor closes the panel
        life.didClose(press: 100)
        _ = life.didFinishClose()
        let first = life.plan(for: .primary, panelShown: false, mouse: true, press: 100)
        let again = life.plan(for: .primary, panelShown: false, mouse: true, press: 100)
        #expect(first == nil && again == nil)
        let next = life.plan(for: .primary, panelShown: false, mouse: true, press: 101)
        #expect(next?.openPanel == true)
    }

    @Test("Press and hold: the opening press delivered again leaves the panel open (B51 K1)")
    func openingPressDeliveredAgain() {
        var life = PopoverLifecycle()
        let open = life.plan(for: .primary, panelShown: false, mouse: true, press: 200)
        #expect(open?.openPanel == true)
        life.willOpen()
        _ = life.didShow()
        #expect(life.isOpeningPress(200))
        let again = life.plan(for: .primary, panelShown: true, mouse: true, press: 200)
        #expect(again == nil)
        // The next click closes it, and is no longer the opening press.
        #expect(!life.isOpeningPress(201))
        let close = life.plan(for: .primary, panelShown: true, mouse: true, press: 201)
        #expect(close == StatusItemClick.Plan(closePanel: true))
        life.didClose(press: 201)
        #expect(!life.isOpeningPress(200))
    }

    @Test("A resign close over the icon swallows its own late click once; later or elsewhere opens")
    func resignCloseOverIcon() {
        func closedByResign(overIcon: Bool) -> PopoverLifecycle {
            var life = PopoverLifecycle()
            _ = life.plan(for: .primary, panelShown: false, mouse: true, press: 15510, now: 100)
            life.willOpen()
            _ = life.didShow()
            if overIcon { life.noteResignCloseOverIcon(now: 101) }
            life.didClose(press: nil) // no left button reported at resign
            _ = life.didFinishClose()
            return life
        }
        // The icon press's action arrives 120 ms later with a new press count.
        var soon = closedByResign(overIcon: true)
        let swallowed = soon.plan(for: .primary, panelShown: false, mouse: true, press: 15512, now: 101.12)
        #expect(swallowed == nil)
        let next = soon.plan(for: .primary, panelShown: false, mouse: true, press: 15513, now: 101.3)
        #expect(next?.openPanel == true) // swallowed once only
        // The same click after the window opens.
        var late = closedByResign(overIcon: true)
        let opens = late.plan(for: .primary, panelShown: false, mouse: true, press: 15512, now: 101.6)
        #expect(opens?.openPanel == true)
        // A resign close elsewhere (a click into another app) leaves the next click alone.
        var elsewhere = closedByResign(overIcon: false)
        let opensElsewhere = elsewhere.plan(for: .primary, panelShown: false, mouse: true, press: 15512, now: 101.12)
        #expect(opensElsewhere?.openPanel == true)
        // Right-click inside the window still shows the menu.
        var right = closedByResign(overIcon: true)
        let menu = right.plan(for: .secondary, panelShown: false, mouse: true, press: 15512, now: 101.12)
        #expect(menu == StatusItemClick.Plan(showMenu: true))
    }

    @Test("A keyboard or Escape close records no press, so the next click opens (B51 K1)")
    func keyboardCloseRecordsNoPress() {
        var life = PopoverLifecycle()
        _ = life.plan(for: .primary, panelShown: false, mouse: true, press: 300)
        life.willOpen()
        _ = life.didShow()
        life.didClose(press: nil) // Escape: no left button down
        _ = life.didFinishClose()
        let next = life.plan(for: .primary, panelShown: false, mouse: true, press: 301)
        #expect(next?.openPanel == true)
    }

    @Test("A genuinely new click opens after a close", arguments: [false, true])
    func newPressAfterClose(closeFinishesFirst: Bool) {
        var life = PopoverLifecycle()
        life.didClose(press: 100)
        if closeFinishesFirst { _ = life.didFinishClose() }
        let action = life.plan(for: .primary, panelShown: false, mouse: true, press: 101)
        if closeFinishesFirst {
            #expect(action?.openPanel == true)
        } else {
            #expect(action == nil && life.isClosing)
            let reopened = life.didFinishClose()
            #expect(reopened)
            let reopenedAgain = life.didFinishClose()
            #expect(!reopenedAgain)
        }
        life.willOpen()
        let startsRefresh = life.didShow()
        #expect(startsRefresh)
    }

    @Test("A direct primary action closes a shown panel; secondary still shows the menu")
    func directActions() {
        var life = PopoverLifecycle()
        life.willOpen()
        _ = life.didShow()
        let close = life.plan(for: .primary, panelShown: true, mouse: true, press: 100)
        #expect(close == StatusItemClick.Plan(closePanel: true))
        life.didClose(press: 100)
        let menu = life.plan(for: .secondary, panelShown: false, mouse: true, press: 100)
        #expect(menu == StatusItemClick.Plan(showMenu: true))
        let primary = life.plan(for: .primary, panelShown: false, mouse: true, press: 100)
        #expect(primary == nil) // Secondary did not consume the equal-count token.
        let reopen = life.didFinishClose()
        #expect(!reopen)
    }

    @Test("A menu handoff cancels a deferred reopen")
    func handoffCancelsDeferredReopen() {
        var life = PopoverLifecycle()
        life.didClose(press: 100)
        life.deferReopen()
        life.invalidate()
        let reopened = life.didFinishClose()
        #expect(!reopened)
    }

    @Test("A changed count after an outside or Escape close opens and consumes the token")
    func outsideCloseDoesNotSwallow() {
        var life = PopoverLifecycle()
        life.didClose(press: 100)
        _ = life.didFinishClose()
        let action = life.plan(for: .primary, panelShown: false, mouse: true, press: 101)
        #expect(action?.openPanel == true)
        let sameCount = life.plan(for: .primary, panelShown: false, mouse: true, press: 100)
        #expect(sameCount?.openPanel == true)
    }

    @Test("A press whose click never arrives cannot swallow the next press")
    func staleFlagClearedByNextPress() {
        var life = PopoverLifecycle()
        life.didClose(press: 100)
        // No action for that press; the next press is well after the close.
        _ = life.didFinishClose()
        let action = life.plan(for: .primary, panelShown: false, mouse: true, press: 102)
        #expect(action?.openPanel == true)
    }

    @Test("An open by another route still ignores a repeat of the closing press")
    func openKeepsHandledPress() {
        var life = PopoverLifecycle()
        life.didClose(press: 100)
        _ = life.didFinishClose()
        life.willOpen(viaShortcut: true)
        _ = life.didShow()
        let repeated = life.plan(for: .primary, panelShown: true, mouse: true, press: 100)
        #expect(repeated == nil)
        let next = life.plan(for: .primary, panelShown: true, mouse: true, press: 101)
        #expect(next == StatusItemClick.Plan(closePanel: true))
    }

    @Test("Keyboard primary bypasses mouse swallowing and defers until closing finishes")
    func keyboardPrimary() {
        var life = PopoverLifecycle()
        life.didClose(press: 100)
        let deferred = life.plan(for: .primary, panelShown: false, mouse: false, press: 100)
        let reopen = life.didFinishClose()
        let keyboard = life.plan(for: .primary, panelShown: false, mouse: false, press: 100)
        let mouse = life.plan(for: .primary, panelShown: false, mouse: true, press: 100)
        #expect(deferred == nil && reopen)
        #expect(keyboard?.openPanel == true)
        #expect(mouse == nil)
    }

    @Test("Settings cancels refresh and deferred reopen, including new keyboard requests")
    func settingsPriority() {
        var life = PopoverLifecycle()
        life.willOpen()
        life.didClose(press: 100)
        life.deferReopen()
        life.requestSettings()
        let keyboard = life.plan(for: .primary, panelShown: false, mouse: false, press: 100)
        let mouse = life.plan(for: .primary, panelShown: false, mouse: true, press: 101)
        let secondary = life.plan(for: .secondary, panelShown: false, mouse: true, press: 100)
        let reopen = life.didFinishClose()
        let refresh = life.didShow()
        let settings = life.takeSettingsRequest()
        let settingsAgain = life.takeSettingsRequest()
        let nextOpen = life.plan(for: .primary, panelShown: false, mouse: false, press: 100)
        #expect(keyboard == nil && mouse == nil && secondary == nil && !reopen && !refresh)
        #expect(settings && !settingsAgain)
        #expect(nextOpen?.openPanel == true)
    }

    @Test("Height cap follows the screen, with a floor for tiny screens")
    func cap() {
        #expect(PanelPresentation.cap(visibleHeight: 1019) == 995)
        #expect(PanelPresentation.cap(visibleHeight: 744) == 720)
        #expect(PanelPresentation.cap(visibleHeight: 200) == PanelPresentation.minimumHeight)
    }

    @Test("An outside click while shown closes the panel")
    func outsideClickCloses() {
        var life = PopoverLifecycle()
        #expect(!life.closesOnOutsideClick(alertHoldsPanel: false, menuTracking: false))
        life.willOpen()
        _ = life.didShow()
        #expect(life.closesOnOutsideClick(alertHoldsPanel: false, menuTracking: false))
    }

    @Test("An outside click is ignored while Settings is pending, an alert holds the panel or a menu tracks")
    func outsideClickIgnored() {
        var life = PopoverLifecycle()
        life.willOpen()
        _ = life.didShow()
        #expect(!life.closesOnOutsideClick(alertHoldsPanel: true, menuTracking: false))
        #expect(!life.closesOnOutsideClick(alertHoldsPanel: false, menuTracking: true))
        life.requestSettings()
        #expect(!life.closesOnOutsideClick(alertHoldsPanel: false, menuTracking: false))
    }

    @Test("Repeated outside clicks during a close never reopen the panel")
    func repeatedOutsideClicks() {
        var life = PopoverLifecycle()
        life.willOpen()
        _ = life.didShow()
        #expect(life.closesOnOutsideClick(alertHoldsPanel: false, menuTracking: false))
        life.didClose(press: 3)
        for _ in 0..<3 { #expect(!life.closesOnOutsideClick(alertHoldsPanel: false, menuTracking: false)) }
        let reopen = life.didFinishClose()
        #expect(!reopen)
        #expect(!life.isShown)
        #expect(!life.closesOnOutsideClick(alertHoldsPanel: false, menuTracking: false))
    }
}
