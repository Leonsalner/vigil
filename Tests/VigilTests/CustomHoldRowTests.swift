import AppKit
import SwiftUI
import Testing
@testable import Vigil

@MainActor
@Suite("Custom hold row")
struct CustomHoldRowTests {
    final class Clock { var now: Date; init(_ now: Date) { self.now = now } }

    /// Renders the row, moves the clock, then presses Return (Start is the default action).
    private func start(_ row: CustomHoldRow, advancing clock: Clock, to later: Date) throws {
        let host = NSHostingView(rootView: row)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 314, height: 90), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        clock.now = later
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                  context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(host.performKeyEquivalent(with: event))
    }

    @Test("Start resolves Until at the click, so a time that just passed means tomorrow")
    func untilResolvesAtClick() throws {
        let calendar = Calendar.current
        let ten = try #require(calendar.nextDate(after: Date(), matching: DateComponents(hour: 10, minute: 0, second: 0), matchingPolicy: .nextTime))
        let clock = Clock(ten.addingTimeInterval(-30))
        var started: [KeepAwakeHold] = []
        let row = CustomHoldRow(panelShown: false, until: true, now: { clock.now }, start: { started.append($0) }, cancel: {})
        try start(row, advancing: clock, to: ten.addingTimeInterval(5))
        let tomorrow = try #require(calendar.nextDate(after: clock.now, matching: DateComponents(hour: 10, minute: 0, second: 0), matchingPolicy: .nextTime))
        #expect(started == [.until(tomorrow)])
    }

    @Test("Start measures For from the click")
    func forResolvesAtClick() throws {
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        var started: [KeepAwakeHold] = []
        let row = CustomHoldRow(panelShown: false, text: "30", now: { clock.now }, start: { started.append($0) }, cancel: {})
        try start(row, advancing: clock, to: clock.now.addingTimeInterval(120))
        #expect(started == [.until(clock.now.addingTimeInterval(1_800))])
    }

    @Test("Each showing starts in For with an empty field, even after Until was picked")
    func showingResetsToFor() throws {
        var started: [KeepAwakeHold] = []
        func row(_ shown: Bool) -> CustomHoldRow {
            CustomHoldRow(panelShown: shown, until: true, start: { started.append($0) }, cancel: {})
        }
        let host = NSHostingView(rootView: row(false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 314, height: 90), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        host.rootView = row(true)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        host.layoutSubtreeIfNeeded()
        // An empty For field cannot start; a kept Until would.
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                  context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        _ = host.performKeyEquivalent(with: event)
        #expect(started.isEmpty)
    }
}
