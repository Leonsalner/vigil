import Foundation
import Testing
@testable import Vigil

/// B40: "Until lid opens" is "Until I dismiss" that returns to Automatic on closed → open.
@MainActor
@Suite("Until lid opens (B40)")
struct UntilLidOpensTests {
    final class Lid { var closed: Bool? = false }

    /// Never started and never reads T3, so only the hold can keep the Mac awake.
    func makeStore(lid: Lid, battery: BatteryReading? = nil, protection: Bool = true, sudoFails: Bool = false) -> ThreadStore {
        var sleepDisabled = "0"
        let closedLid = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" {
                if sudoFails { return (1, Data()) }
                sleepDisabled = arguments.last!
                return (0, Data())
            }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        })
        closedLid.enabled = protection
        if protection { closedLid.update(wantsHold: true); closedLid.update(wantsHold: false) }
        return ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-b40"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 1) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { battery }),
            closedLid: closedLid,
            releaseSleep: ReleaseSleepController(operations: FakeReleaseSleep.inert),
            lidClosed: { lid.closed })
    }

    @Test("Stays on while the lid is only ever open, like Until I dismiss")
    func lidNeverClosed() {
        let lid = Lid()
        let store = makeStore(lid: lid)
        store.hold = .untilLidOpens
        let base = Date()
        for second in 0..<5 { store.evaluateKeepAwake(now: base.addingTimeInterval(TimeInterval(second))) }
        #expect(store.hold == .untilLidOpens)
        #expect(store.keepAwakeDecision.hold && store.keepAwakeDecision.reason == .untilLidOpens)
        #expect(store.keepAwakeDecision.assertionName == "Vigil — until the lid opens")
    }

    @Test("Ends after open → closed → open and returns to Automatic")
    func endsWhenLidOpens() {
        let lid = Lid()
        let store = makeStore(lid: lid)
        store.hold = .untilLidOpens
        let base = Date()
        store.evaluateKeepAwake(now: base)
        lid.closed = true
        store.evaluateKeepAwake(now: base.addingTimeInterval(1))
        #expect(store.hold == .untilLidOpens && store.keepAwakeDecision.hold)
        lid.closed = false
        store.evaluateKeepAwake(now: base.addingTimeInterval(2))
        #expect(store.hold == .automatic)
        #expect(store.keepAwakeDecision.reason != .untilLidOpens)
    }

    @Test("Choosing it again after a close starts fresh")
    func reselectClearsSeenClose() {
        let lid = Lid()
        let store = makeStore(lid: lid)
        store.hold = .untilLidOpens
        lid.closed = true
        store.evaluateKeepAwake(now: Date())
        store.hold = .untilDismissed
        lid.closed = false
        store.hold = .untilLidOpens
        store.evaluateKeepAwake(now: Date())
        #expect(store.hold == .untilLidOpens)
    }

    @Test("An unreadable lid never ends it")
    func unreadableLid() {
        let lid = Lid()
        let store = makeStore(lid: lid)
        store.hold = .untilLidOpens
        lid.closed = true
        store.evaluateKeepAwake(now: Date())
        lid.closed = nil
        store.evaluateKeepAwake(now: Date())
        #expect(store.hold == .untilLidOpens && store.keepAwakeDecision.hold)
    }

    @Test("Waking with the lid open ends it even if the close was never seen; an unreadable lid does not")
    func endsOnWakeWithLidOpen() {
        let lid = Lid()
        let store = makeStore(lid: lid)
        store.hold = .untilLidOpens
        lid.closed = nil
        store.handleWake()
        #expect(store.hold == .untilLidOpens)
        lid.closed = true
        store.handleWake()
        #expect(store.hold == .untilLidOpens)
        lid.closed = false
        store.handleWake()
        #expect(store.hold == .automatic)
    }

    @Test("Honours the battery cutoff like other manual holds")
    func batteryCutoff() {
        let low = BatteryReading(percent: 5, isOnBatteryPower: true)
        let store = makeStore(lid: Lid(), battery: low)
        store.batteryMonitor.refresh()
        store.hold = .untilLidOpens
        store.evaluateKeepAwake(now: Date())
        #expect(store.keepAwakeDecision.hold)
        store.manualHoldsHonorCutoff = true
        store.evaluateKeepAwake(now: Date())
        #expect(!store.keepAwakeDecision.hold && store.keepAwakeDecision.release == .holdPausedByCutoff(percent: 5))
        #expect(store.hold == .untilLidOpens)
    }

    @Test("Menu row sits after Until I dismiss; greyed or hidden per protection and lid state")
    func menuRow() throws {
        func row(_ store: ThreadStore) -> MenuNode? {
            PanelMenus.rightNow(store: store, presets: [.timed(900)], custom: {}).first { $0.title == "Until lid opens" }
        }
        let ready = makeStore(lid: Lid())
        let titles = PanelMenus.rightNow(store: ready, presets: [.timed(900)], custom: {}).compactMap(\.title)
        #expect(Array(titles.prefix(4)) == ["Automatic", "Until I dismiss", "Until lid opens", "For 15 min"])
        let readyRow = try #require(row(ready))
        #expect(readyRow.isEnabled && !readyRow.isChecked)
        readyRow.perform()
        #expect(ready.hold == .untilLidOpens)
        #expect(row(ready)?.isChecked == true)
        #expect(!PanelMenus.rightNow(store: ready, presets: [.timed(900)], custom: {}).contains { $0.title == "+15 min" })

        let off = try #require(row(makeStore(lid: Lid(), protection: false)))
        #expect(!off.isEnabled)
        guard case .item(_, _, _, _, _, let offTip, _) = off else { Issue.record("not an item"); return }
        #expect(offTip == "Turn on Keep awake with the lid closed in Settings")

        let setup = try #require(row(makeStore(lid: Lid(), sudoFails: true)))
        #expect(!setup.isEnabled)
        guard case .item(_, _, _, _, _, let setupTip, _) = setup else { Issue.record("not an item"); return }
        #expect(setupTip == "Closed-lid protection needs setup")

        let desktop = Lid()
        desktop.closed = nil
        #expect(row(makeStore(lid: desktop)) == nil)
    }

    @Test("Awake line and display line name the lid")
    func copy() {
        let decision = KeepAwakeDecision.holding(.untilLidOpens, memory: KeepAwakeMemory())
        #expect(AwakeLine.text(decision: decision, failed: false, now: Date(), hold: .untilLidOpens)
            == "Keeping Mac awake · until lid opens")
        #expect(decision.displayLine(now: Date(), settings: KeepAwakeSettings()) == "Keeping the Mac awake — until the lid opens")
        #expect(RightNowHold.untilLidOpens.hold(now: Date()) == .untilLidOpens)
    }
}
