import AppKit
import SwiftUI
import Testing
@testable import Vigil

@MainActor
@Suite("Quota pace presentation", .serialized)
struct QuotaPacePresentationTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/pace-visual-refinement")

    private func key(_ slot: String, _ minutes: Int, _ model: String? = nil, provider: String = "codex") -> QuotaKey {
        QuotaKey(provider: provider, slot: slot, durationMinutes: minutes, modelID: model)
    }

    @Test("Panel selection excludes other details and ignores an old dismissal")
    func selection() {
        var selected: QuotaDetailSelection?
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let key = key("codex2", 10_080)
        let quota = QuotaDetailSelection.presented(.quota(key), selection: binding)
        let ticket = QuotaDetailSelection.presented(.ticket("codex2"), selection: binding)
        quota.wrappedValue = true
        #expect(quota.wrappedValue && !ticket.wrappedValue)
        ticket.wrappedValue = true
        quota.wrappedValue = false
        #expect(ticket.wrappedValue)
        selected = nil // panel closure
        #expect(!quota.wrappedValue && !ticket.wrappedValue)
        quota.wrappedValue = true
        quota.wrappedValue = false // Escape / outside dismissal
        #expect(selected == nil)
    }

    @Test("Row and ticket clicks are one write each, never nil in between")
    func toggled() {
        var writes: [QuotaDetailSelection?] = []
        var selected: QuotaDetailSelection?
        let binding = Binding(get: { selected }, set: { selected = $0; writes.append($0) })
        let host = QuotaDetailSelection.accountPresented(provider: "codex", slot: "codex", selection: binding)
        let fiveHour = QuotaDetailSelection.quota(key("codex", 300))
        let weekly = QuotaDetailSelection.quota(key("codex", 10_080))
        let steps: [(QuotaDetailSelection, QuotaDetailSelection?)] = [
            (fiveHour, fiveHour), // open
            (weekly, weekly), // same account, other row
            (.ticket("codex"), .ticket("codex")), // quota → ticket
            (fiveHour, fiveHour), // ticket → quota
            (.quota(key("codex2", 300)), .quota(key("codex2", 300))), // other account
            (.quota(key("codex2", 300)), nil), // same row closes
        ]
        for (click, expected) in steps {
            writes = []
            QuotaDetailSelection.open(click, selection: binding)
            #expect(writes.count == 1 && selected == expected, "\(click)")
        }
        #expect(QuotaDetailSelection.toggled(nil, weekly) == weekly)
        #expect(QuotaDetailSelection.toggled(.ticket("codex"), .ticket("codex")) == nil)
        selected = weekly
        host.wrappedValue = false // Escape / AppKit close
        #expect(selected == nil)
    }

    @Test("A blank-panel click closes at mouse-up; row clicks and presses inside the popup do not")
    func blankPanelDismissal() {
        let a = QuotaDetailSelection.quota(key("codex", 300))
        let b = QuotaDetailSelection.quota(key("codex", 10_080))
        final class Box { var value = DetailPopupDismissal<QuotaDetailSelection>()
            func mouseDown(inPopup: Bool, selection: QuotaDetailSelection?) { value.mouseDown(inPopup: inPopup, selection: selection) }
            func up(_ selection: QuotaDetailSelection?) -> Bool { value.mouseUp(selection: selection) } }
        let d = Box()
        d.mouseDown(inPopup: false, selection: a)
        #expect(d.up(a)) // unchanged: blank panel
        d.mouseDown(inPopup: false, selection: a)
        #expect(!d.up(b)) // a row switched it
        d.mouseDown(inPopup: false, selection: a)
        #expect(!d.up(nil)) // same row or panel close already cleared it
        d.mouseDown(inPopup: true, selection: a)
        #expect(!d.up(a)) // inside the popup
        #expect(!d.up(a)) // a release with no press
        d.mouseDown(inPopup: false, selection: nil)
        #expect(!d.up(nil)) // nothing open
    }

    @Test("Popup controller: open, same-account swap without a close, other account, Escape, outside and blank clicks")
    func popupController() {
        var selected: QuotaDetailSelection?
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        let anchorA = NSView(frame: NSRect(x: 0, y: 300, width: 380, height: 1))
        let anchorB = NSView(frame: NSRect(x: 0, y: 100, width: 380, height: 1))
        window.contentView?.addSubview(anchorA)
        window.contentView?.addSubview(anchorB)
        let presentedA = QuotaDetailSelection.accountPresented(provider: "codex", slot: "codex", selection: binding)
        let presentedB = QuotaDetailSelection.accountPresented(provider: "codex", slot: "codex2", selection: binding)
        var dismissals = 0, shows = 0
        func controller(_ presented: Binding<Bool>) -> DetailPopupController {
            let c = DetailPopupController()
            c.selection = { selected }
            c.dismiss = { dismissals += 1; presented.wrappedValue = false }
            c.showPopover = { _, _ in shows += 1 }
            return c
        }
        let popA = controller(presentedA), popB = controller(presentedB)
        func render() {
            popA.update(presented: presentedA.wrappedValue, content: AnyView(Text(String(describing: selected))), anchor: anchorA, animates: false)
            popB.update(presented: presentedB.wrappedValue, content: AnyView(Text(String(describing: selected))), anchor: anchorB, animates: false)
        }
        defer { popA.close(); popB.close() }
        let now: (@escaping @MainActor @Sendable () -> Void) -> Void = { $0() }

        QuotaDetailSelection.open(.quota(key("codex", 300)), selection: binding)
        render()
        #expect(popA.isOpen && !popB.isOpen)
        let shown = popA.popover
        QuotaDetailSelection.open(.quota(key("codex", 10_080)), selection: binding) // same account: swap
        render()
        #expect(popA.popover === shown && popA.isOpen && shows == 1 && dismissals == 0)
        // A row click inside the panel: the press outside the popup, the action switches, no close.
        popA.handle(.leftMouseDown, inPopup: false)
        QuotaDetailSelection.open(.ticket("codex"), selection: binding)
        popA.handle(.leftMouseUp, inPopup: false, afterAction: now)
        render()
        #expect(popA.isOpen && shows == 1 && selected == .ticket("codex") && dismissals == 0)
        // Other account: A closes, B opens.
        QuotaDetailSelection.open(.quota(key("codex2", 300)), selection: binding)
        render()
        #expect(!popA.isOpen && popB.isOpen && dismissals == 0)
        // Blank-panel click: unchanged selection at mouse-up closes.
        popB.handle(.leftMouseDown, inPopup: false)
        popB.handle(.leftMouseUp, inPopup: false, afterAction: now)
        render()
        #expect(selected == nil && !popB.isOpen && dismissals == 1)
        // Escape (the cancel button) and an outside click (the panel closes) clear the selection.
        QuotaDetailSelection.open(.quota(key("codex", 300)), selection: binding)
        render()
        #expect(popA.isOpen)
        selected = nil // Escape
        render()
        #expect(!popA.isOpen)
        QuotaDetailSelection.open(.quota(key("codex", 300)), selection: binding)
        render()
        popA.handle(.leftMouseDown, inPopup: true) // a click inside the popup never closes it
        popA.handle(.leftMouseUp, inPopup: true, afterAction: now)
        #expect(popA.isOpen)
        selected = nil // the panel closed on an outside click
        render()
        #expect(!popA.isOpen && !popB.isOpen && dismissals == 1)
    }

    @Test("Rapid close and reopen isolates the new popup from the old close callback and collapsed content")
    func popupReopening() throws {
        let entries = [entry("codex", "codex", "fiveHour", "5 hours", 300, 35),
                       entry("codex", "codex", "weekly", "Weekly", 10_080, 62)]
        var selected: QuotaDetailSelection? = .quota(entries[0].key)
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        let anchor = NSView(frame: NSRect(x: 0, y: 300, width: 380, height: 1))
        window.contentView?.addSubview(anchor)
        let controller = DetailPopupController()
        controller.dismiss = { selected = nil }
        var shows = 0
        controller.showPopover = { _, _ in shows += 1 }
        func render() {
            controller.update(presented: selected != nil,
                              content: AnyView(QuotaAccountDetails(name: "codex", provider: .codex, entries: entries,
                                                                  selection: binding, now: Self.now)),
                              anchor: anchor, animates: true)
        }
        defer { controller.close() }
        render()
        let closing = controller.popover
        let closingHost = closing.contentViewController
        selected = nil
        render()
        selected = .quota(entries[0].key)
        render()
        #expect(controller.popover !== closing)
        #expect(controller.popover.contentViewController !== closingHost)
        controller.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: closing))
        #expect(controller.isOpen && selected == .quota(entries[0].key) && shows == 2)

        let host = try #require(controller.popover.contentViewController as? NSHostingController<AnyView>)
        let hidden = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 80), styleMask: [.borderless], backing: .buffered, defer: false)
        hidden.contentViewController = host
        defer { hidden.contentViewController = nil }
        for _ in 0..<6 {
            host.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        let settled = controller.targetSize
        #expect((settled?.height ?? 0) > 150, "The reopened popup includes controls and forecasts")
        // A late size report from the closing popover never resizes the new one.
        controller.report(CGSize(width: 280, height: 40), for: closing)
        #expect(controller.targetSize == settled && controller.popover.contentSize == settled)
        // A real AppKit dismissal of the current presentation still clears the selection.
        controller.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: controller.popover))
        #expect(!controller.isOpen && selected == nil)
    }

    @Test("The two Claude accounts have separate popups and retained selections")
    func claudeAccountPopups() {
        var selected: QuotaDetailSelection?
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let first = QuotaDetailSelection.quotaPresented(provider: "claude", slot: "claude", selection: binding)
        let second = QuotaDetailSelection.quotaPresented(provider: "claude", slot: "claude2", selection: binding)
        let secondKey = key("claude2", 300, provider: "claude")
        selected = .quota(secondKey)
        #expect(second.wrappedValue && !first.wrappedValue)
        #expect(QuotaDetailSelection.retained(.quota(secondKey), provider: "claude", slot: "claude", available: []) == .quota(secondKey))
        #expect(QuotaDetailSelection.retained(.quota(secondKey), provider: "claude", slot: "claude2", available: []) == nil)
    }

    @Test("Account popups stay open across tabs and never clear a replacement")
    func accountPresentation() {
        var selected: QuotaDetailSelection?
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let a = QuotaDetailSelection.quotaPresented(provider: "codex", slot: "codex", selection: binding)
        let b = QuotaDetailSelection.quotaPresented(provider: "codex", slot: "codex2", selection: binding)
        let ticketA = QuotaDetailSelection.presented(.ticket("codex"), selection: binding)
        a.wrappedValue = true
        #expect(selected == nil) // presenting never invents a key
        selected = .quota(key("codex", 300))
        #expect(a.wrappedValue && !b.wrappedValue && !ticketA.wrappedValue)
        selected = .quota(key("codex", 10_080)) // tab change
        #expect(a.wrappedValue)
        ticketA.wrappedValue = true
        #expect(!a.wrappedValue && ticketA.wrappedValue)
        a.wrappedValue = false // delayed quota dismissal
        #expect(selected == .ticket("codex"))
        selected = .quota(key("codex", 300))
        selected = .quota(key("codex2", 300)) // account A → B
        a.wrappedValue = false // A's delayed dismissal
        #expect(b.wrappedValue && selected == .quota(key("codex2", 300)))
        b.wrappedValue = false
        #expect(selected == nil)
        // Close then reopen: nothing is presented until a row is activated.
        #expect(!a.wrappedValue && !b.wrappedValue)
    }

    @Test("Removed keys clear only their account's selection, never substituting a sibling")
    func availability() {
        let model = key("claude", 10_080, "opus", provider: "claude")
        let weekly = key("claude", 10_080, provider: "claude")
        let five = key("claude", 300, provider: "claude")
        let full = [five, weekly, model]
        let hidden = [five, weekly] // text-only / hidden model modes
        #expect(QuotaDetailSelection.retained(.quota(model), provider: "claude", slot: "claude", available: full) == .quota(model))
        #expect(QuotaDetailSelection.retained(.quota(model), provider: "claude", slot: "claude", available: hidden) == nil)
        #expect(QuotaDetailSelection.retained(.quota(weekly), provider: "claude", slot: "claude", available: []) == nil)
        #expect(QuotaDetailSelection.retained(.ticket("codex"), provider: "claude", slot: "claude", available: []) == .ticket("codex"))
        let other = QuotaDetailSelection.quota(key("codex", 300))
        #expect(QuotaDetailSelection.retained(other, provider: "claude", slot: "claude", available: []) == other)
    }

    @Test("One segment per limit: 5 hours, Weekly, then each model")
    func navigation() {
        func titles(_ entries: [QuotaPaceDetailItem]) -> [String] { QuotaAccountNavigation(entries).tabs.map(\.title) }
        let five = entry("claude", "claude2", "fiveHour", "5 hours", 300, 20)
        let weekly = entry("claude", "claude2", "weekly", "Weekly", 10_080, 40)
        let fable = entry("claude", "claude2", "model-fable", "Fable · weekly", 10_080, 30, model: "fable", scope: "Fable")
        let tabs = QuotaAccountNavigation([five, weekly, fable]).tabs
        #expect(tabs.map(\.title) == ["5 hours", "Weekly", "Fable"])
        #expect(tabs.map(\.key) == [five.key, weekly.key, fable.key]) // the Fable row's key selects the Fable tab
        #expect(tabs.map(\.help) == [nil, nil, "Fable weekly limit"])
        // Accounts without model limits keep two segments.
        #expect(titles([five, weekly]) == ["5 hours", "Weekly"])
        #expect(titles([entry("codex", "codex", "weekly", "Weekly", 10_080, 10)]) == ["Weekly"])
        // Models only, and duplicate display names suffixed with the model id.
        let a = entry("claude", "claude", "model-a", "Sonnet · weekly", 10_080, 10, model: "a", scope: "Sonnet")
        let b = entry("claude", "claude", "model-b", "Sonnet · weekly", 10_080, 10, model: "b", scope: "Sonnet")
        #expect(titles([five, a, b]) == ["5 hours", "Sonnet (a)", "Sonnet (b)"])
    }

    @Test("The model segment carries its hover help and VoiceOver label")
    func segmentHelp() throws {
        let entries = [entry("claude", "claude2", "fiveHour", "5 hours", 300, 20), entry("claude", "claude2", "weekly", "Weekly", 10_080, 40),
                       entry("claude", "claude2", "model-fable", "Fable · weekly", 10_080, 30, model: "fable", scope: "Fable")]
        let host = NSHostingView(rootView: QuotaAccountDetails(name: "claude2", provider: .claude, entries: entries,
                                                               selection: .constant(.quota(entries[2].key)), now: Self.now))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        func segmented(_ view: NSView) -> NSSegmentedControl? {
            (view as? NSSegmentedControl) ?? view.subviews.lazy.compactMap(segmented).first
        }
        let control = try #require(segmented(host))
        #expect(control.segmentCount == 3 && control.selectedSegment == 2)
        #expect(control.label(forSegment: 2) == "Fable")
        // The native segment's tooltip is also its VoiceOver help.
        #expect(control.toolTip(forSegment: 2) == "Fable weekly limit")
        #expect(control.toolTip(forSegment: 0) ?? "" == "")
    }

    @Test("Each entry keeps its own key, values and evidence")
    func entries() {
        let now = Self.now
        func item(_ id: String, _ used: Double, _ model: String?) -> UsageWindowItem {
            UsageWindowItem(id: id, label: id, window: UsageWindow(durationMinutes: 10_080, usedPercent: used, resetsAt: now.addingTimeInterval(302_400), observedAt: now),
                            retainedAge: nil, modelID: model)
        }
        let a = QuotaPaceDetailItem(provider: "claude", slot: "claude", item: item("a", 10, "a"), now: now,
                                    evidence: .init(invalidation: .usageDropped), scope: "Same")
        let b = QuotaPaceDetailItem(provider: "claude", slot: "claude", item: item("b", 70, "b"), now: now, evidence: .init(), scope: "Same")
        #expect(a.id != b.id && a.key.modelID == "a" && b.key.modelID == "b")
        #expect(a.pace.average == .invalidated(.usageDropped) && b.pace.average != a.pace.average)
        #expect(a.pace.position == .below && b.pace.position == .above)
        #expect(!a.lastKnown)
    }

    @Test("Copy keeps every distinct reason and the inclusive even-pace band")
    func copy() {
        let now = Self.now
        let at = UsageWindow(durationMinutes: 300, usedPercent: 52, resetsAt: now.addingTimeInterval(9_000), observedAt: now)
        let pace = QuotaPace(window: at, fresh: true, now: now)
        #expect(pace.position == .on && pace.position.rawValue == "At even pace" && pace.position.symbol == "arrow.right")
        #expect(QuotaPace(window: at, fresh: false, now: now).position.symbol == nil)
        let texts = [QuotaPace.Projection.collecting, .tooLittle, .tooEarly, .unavailable, .resetDue, .limitReached, .invalidated(.usageDropped)].map(\.text)
        #expect(Set(texts).count == texts.count)
        #expect(QuotaPace.Invalidation.usageDropped.rawValue != QuotaPace.Invalidation.resetChanged.rawValue)
        #expect(QuotaPace.Invalidation.resetChanged.rawValue == "Reset time changed unexpectedly")
        #expect(QuotaPace.Invalidation.resetChanged.text == "Provider moved the reset time")
        #expect(QuotaPace.Invalidation.usageDropped.text == QuotaPace.Invalidation.usageDropped.rawValue)
        // Long leads read as days and hours, never "~107h".
        #expect(QuotaPace.Projection.runsOut(lead: 107 * 3_600).text == "Runs out ~4d 11h before reset")
        #expect(QuotaPace.Projection.runsOut(lead: 48 * 3_600 + 600).text == "Runs out ~2d before reset")
        #expect(QuotaPace.Projection.runsOut(lead: 7 * 3_600).text == "Runs out ~7h before reset")
        #expect(QuotaPace.Projection.runsOut(lead: 2_700).text == "Runs out ~45m before reset")
        #expect(QuotaPace.lead(23.6 * 3_600) == "1d")
        // Just under an hour rounds to "1h", never "60m".
        #expect(QuotaPace.Projection.runsOut(lead: 3_590).text == "Runs out ~1h before reset")
        #expect(QuotaPace.lead(3_569) == "59m")
    }

    @Test("Recent labels report zero span and signed measured change")
    func recentLabels() {
        let now = Self.now
        let w = UsageWindow(durationMinutes: 300, usedPercent: 30, resetsAt: now.addingTimeInterval(9_000), observedAt: now)
        func details(_ samples: [QuotaPace.Measurement]) -> QuotaPaceDetails {
            QuotaPaceDetails(window: w, pace: QuotaPace(window: w, fresh: true, now: now, evidence: .init(recent: samples)), now: now)
        }
        #expect(details([.init(used: 30, at: now)]).recentLabel == "Recent measured · last 0m (+0 points)")
        #expect(details([.init(used: 31, at: now.addingTimeInterval(-1_800)), .init(used: 30, at: now)]).recentLabel.contains("last 30m (-1 point)"))
        // One point is singular; a small drop that rounds to zero reads like other zeros.
        #expect(details([.init(used: 29, at: now.addingTimeInterval(-1_800)), .init(used: 30, at: now)]).recentLabel.hasSuffix("(+1 point)"))
        #expect(details([.init(used: 30.3, at: now.addingTimeInterval(-1_800)), .init(used: 30, at: now)]).recentLabel.hasSuffix("(+0 points)"))
    }

    /// Painted rows (non-background) in one pixel column of an 8 pt bar drawn 10 pt below the top.
    private func painted(_ bar: UsageBar, scale: CGFloat, scheme: ColorScheme, column: CGFloat) throws -> (first: Int, count: Int, height: Int) {
        let background = scheme == .dark ? Color.black : Color.white
        let view = bar.frame(width: 200).padding(10).background(background).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        let rep = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        let x = Int((10 + column) * scale)
        let rows = (0..<rep.pixelsHigh).filter { y in
            let c = rep.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
            let base: CGFloat = scheme == .dark ? 0 : 1
            return abs(c.redComponent - base) > 0.03 || abs(c.greenComponent - base) > 0.03 || abs(c.blueComponent - base) > 0.03
        }
        return (rows.first ?? -1, rows.count, rep.pixelsHigh)
    }

    @Test("Bar paints an 8 pt track with or without the contained marker")
    func barGeometry() throws {
        for scheme in [ColorScheme.light, .dark] {
            for scale in [1.0, 2.0] as [CGFloat] {
                for percent in [0.0, 50, 80, 95, 100] {
                    let plain = try painted(UsageBar(percent: percent), scale: scale, scheme: scheme, column: 150)
                    #expect(plain.height == Int(28 * scale))
                    #expect(plain.first == Int(10 * scale) && plain.count == Int(8 * scale))
                    for elapsed in [0.0, 30, 100] {
                        let bar = UsageBar(percent: percent, elapsedPercent: elapsed)
                        let track = try painted(bar, scale: scale, scheme: scheme, column: 150)
                        #expect(track.first == plain.first && track.count == plain.count && track.height == plain.height)
                    }
                    // Marker core column at 30 %: 6 pt inside the 8 pt track, nothing outside it.
                    let marker = try painted(UsageBar(percent: percent, elapsedPercent: 30), scale: scale, scheme: scheme, column: 60.25)
                    #expect(marker.first >= Int(10 * scale) && marker.first + marker.count <= Int(18 * scale))
                }
            }
        }
        let renderer = ImageRenderer(content: VStack(spacing: 6) {
            ForEach([0.0, 50, 80, 95, 100], id: \.self) { UsageBar(percent: $0, elapsedPercent: $0 == 50 ? nil : 100 - $0).frame(width: 200) }
        }.padding(10).background(Color.white))
        renderer.scale = 2
        let rep = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        try FileManager.default.createDirectory(at: Self.output, withIntermediateDirectories: true)
        try #require(rep.representation(using: .png, properties: [:])).write(to: Self.output.appendingPathComponent("bars@2x.png"))
    }

    private func entry(_ provider: String, _ slot: String, _ id: String, _ label: String, _ minutes: Int, _ used: Double,
                       model: String? = nil, scope: String? = nil, evidence: QuotaPace.Evidence = .init()) -> QuotaPaceDetailItem {
        let now = Self.now
        let w = UsageWindow(durationMinutes: minutes, usedPercent: used, resetsAt: now.addingTimeInterval(Double(minutes) * 30), observedAt: now.addingTimeInterval(-300))
        return QuotaPaceDetailItem(provider: provider, slot: slot, item: UsageWindowItem(id: id, label: label, window: w, retainedAge: nil, modelID: model),
                                   now: now, evidence: evidence, scope: scope)
    }

    /// Hidden window capture at the view's intrinsic size; rejects blank output.
    private func hosted<V: View>(_ view: V, name: String) throws -> CGSize {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        // Height readers settle over a few passes, as in the real popover.
        var size = host.fittingSize
        for _ in 0..<6 {
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            size = host.fittingSize
        }
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let colors = Set(stride(from: 0, to: bitmap.pixelsWide, by: 7).flatMap { x in
            stride(from: 0, to: bitmap.pixelsHigh, by: 7).map { bitmap.colorAt(x: x, y: $0)?.description ?? "" }
        })
        #expect(colors.count > 3, "blank capture \(name)")
        try FileManager.default.createDirectory(at: Self.output, withIntermediateDirectories: true)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: Self.output.appendingPathComponent(name + ".png"))
        #expect(!window.isVisible)
        window.contentView = nil
        return size
    }

    @Test("Compact popups size to the selected pane and fit the cap")
    func popups() throws {
        let now = Self.now
        let tall = QuotaPace.Evidence(invalidation: .resetChanged)
        let codex = [entry("codex", "codex2", "fiveHour", "5 hours", 300, 35), entry("codex", "codex2", "weekly", "Weekly", 10_080, 62, evidence: tall)]
        let claude = [entry("claude", "claude", "fiveHour", "5 hours", 300, 20), entry("claude", "claude", "weekly", "Weekly", 10_080, 40)]
            + ["Opus", "Sonnet", "Sonnet", "A very long model display name for testing"].enumerated().map { index, name in
                entry("claude", "claude", "model-\(index)", "\(name) · weekly", 10_080, Double(10 + index * 20), model: "m\(index)", scope: name)
            }
        let cases: [(String, MenuBarProvider, [QuotaPaceDetailItem])] = [
            ("codex-dual", .codex, codex),
            ("codex-weekly-only", .codex, [codex[1]]),
            ("claude-full-bars", .claude, claude),
            ("claude-models-only", .claude, [claude[0]] + Array(claude[2...])),
            ("claude-text-only", .claude, Array(claude[0...1])),
            ("claude2-fable", .claude, Array(claude[0...1]) + [entry("claude", "claude", "model-fable", "Fable · weekly", 10_080, 30, model: "fable", scope: "Fable")]),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, provider, entries) in cases {
                var sizes: [CGSize] = []
                for entry in entries {
                    let view = QuotaAccountDetails(name: "Codex · A long account nickname that truncates", provider: provider, entries: entries,
                                                   selection: .constant(.quota(entry.key)), now: now)
                        .environment(\.colorScheme, scheme)
                        .background(scheme == .dark ? Color(white: 0.15) : Color.white)
                    let size = try hosted(view, name: "popup-\(name)-\(entry.item.id)-\(scheme)")
                    sizes.append(size)
                    #expect(size.width == 280 && size.height <= 420)
                }
                // Each tab sizes to its own pane: the taller weekly pane grows the popup.
                if name == "codex-dual" { #expect(sizes[1].height > sizes[0].height, "\(sizes)") }
                // Weekly and model tabs share one control row and same-shaped panes: no tab is taller.
                if name == "claude-full-bars" { #expect(Set(sizes.map(\.height)).count == 1, "\(sizes)") }
            }
        }
        let capped = QuotaAccountDetails(name: "claude", provider: .claude, entries: claude, selection: .constant(.quota(claude[0].key)), now: now, maxHeight: 200)
        #expect(try hosted(capped, name: "popup-capped").height <= 200)
    }

    /// First pixel row from the top with dark (text) paint, once the host has settled at its
    /// natural height and then been made `extra` points taller, as AppKit's lagging window is.
    private func firstInkRow<V: View>(_ view: V, extra: CGFloat) throws -> Int {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .light).background(Color.white))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        var size = host.fittingSize
        for _ in 0..<6 {
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            size = host.fittingSize
        }
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: CGSize(width: size.width, height: size.height + extra))
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let row = (0..<bitmap.pixelsHigh).first { y in
            stride(from: 0, to: bitmap.pixelsWide, by: 2).contains { x in
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return c.alphaComponent > 0.5 && c.redComponent + c.greenComponent + c.blueComponent < 1.5
            }
        }
        return try #require(row)
    }

    @Test("Popup header stays at the top while the window is taller or shorter than its content")
    func popupTopAligned() throws {
        let entries = [entry("codex", "codex2", "fiveHour", "5 hours", 300, 35), entry("codex", "codex2", "weekly", "Weekly", 10_080, 62)]
        let view = QuotaAccountDetails(name: "codex2", provider: .codex, entries: entries, selection: .constant(.quota(entries[0].key)), now: Self.now)
        // AppKit animates the popover to a tab's new height; the header must not move meanwhile,
        // whether the window is still taller (shrinking) or still shorter (growing).
        let settled = try firstInkRow(view, extra: 0)
        #expect(settled > 0 && settled < 40)
        #expect(try firstInkRow(view, extra: 120) == settled)
        #expect(try firstInkRow(view, extra: -60) == settled)
    }

    /// The settled natural size of a view in its own host: the reference a popover should reach.
    private func naturalSize<V: View>(_ view: V) -> CGSize {
        let host = NSHostingView(rootView: view)
        var size = host.fittingSize
        for _ in 0..<6 {
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            size = host.fittingSize
        }
        return size
    }

    @Test("Popup reaches its full content size from a cold short start and across tab switches")
    func popupNotClipped() throws {
        // The weekly pane carries an extra invalidation line, so it is the taller tab.
        let tall = QuotaPace.Evidence(invalidation: .resetChanged)
        let codex = [entry("codex", "codex2", "fiveHour", "5 hours", 300, 35), entry("codex", "codex2", "weekly", "Weekly", 10_080, 62, evidence: tall)]
        let claude = [entry("claude", "claude", "fiveHour", "5 hours", 300, 20), entry("claude", "claude", "weekly", "Weekly", 10_080, 40),
                      entry("claude", "claude", "model-fable", "Fable · weekly", 10_080, 30, model: "fable", scope: "Fable")]
        let cases: [(String, MenuBarProvider, [QuotaPaceDetailItem], [QuotaKey], CGFloat)] = [
            // Short, tall, short again in the same host (an in-place tab switch).
            ("codex", .codex, codex, [codex[0].key, codex[1].key, codex[0].key], 420),
            ("capped", .claude, claude, [claude[1].key], 200),
        ]
        for (name, provider, entries, keys, cap) in cases {
            func details(_ key: QuotaKey) -> QuotaAccountDetails {
                QuotaAccountDetails(name: name, provider: provider, entries: entries, selection: .constant(.quota(key)), now: Self.now, maxHeight: cap)
            }
            // As production: the controller sizes its popover from the content's reports.
            let (controller, anchor, owner) = stubbedPopup()
            defer { controller.close(); _ = owner }
            func render(_ key: QuotaKey) {
                controller.update(presented: true, content: AnyView(details(key)), anchor: anchor, animates: true)
            }
            render(keys[0])
            // A header-only first report applies at once and is superseded once the content lays out.
            let headerOnly = CGSize(width: QuotaAccountDetails.width, height: 74)
            controller.report(headerOnly, for: controller.popover)
            #expect(controller.popover.contentSize == headerOnly)
            let host = try #require(controller.popover.contentViewController)
            let hidden = NSWindow(contentRect: NSRect(x: 0, y: 0, width: QuotaAccountDetails.width, height: 80),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            hidden.contentViewController = host
            defer { hidden.contentViewController = nil }
            var heights: [CGFloat] = []
            for (index, key) in keys.enumerated() {
                if index > 0 { render(key) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                let expected = naturalSize(details(key))
                let target = try #require(controller.targetSize)
                #expect(expected.height > 150 && expected.height <= cap, "\(name) \(index) natural \(expected)")
                #expect(target.width == expected.width && abs(target.height - expected.height) <= 0.5, "\(name) \(index) target \(target) natural \(expected)")
                // Never shown, so each size applies at once.
                #expect(controller.popover.contentSize == target, "\(name) \(index)")
                heights.append(target.height)
            }
            if keys.count == 3 { #expect(heights[1] > heights[0] && abs(heights[2] - heights[0]) <= 0.5, "\(name) \(heights)") }
        }
    }

    /// A controller with a stubbed show, anchored in an off-screen window (returned to keep it alive).
    private func stubbedPopup() -> (DetailPopupController, NSView, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        let anchor = NSView(frame: NSRect(x: 0, y: 300, width: 380, height: 1))
        window.contentView?.addSubview(anchor)
        let controller = DetailPopupController()
        controller.showPopover = { _, _ in }
        return (controller, anchor, window)
    }

    @Test("A popup takes its own content's size, and without motion applies it at once")
    func popupSizeImmediate() throws {
        let (controller, anchor, owner) = stubbedPopup()
        defer { controller.close(); _ = owner }
        controller.update(presented: true, content: AnyView(AwakeBlockersList(names: ["Xcode", "Music"])), anchor: anchor, animates: false)
        let host = try #require(controller.popover.contentViewController)
        let hidden = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 80), styleMask: [.borderless], backing: .buffered, defer: false)
        hidden.contentViewController = host
        defer { hidden.contentViewController = nil }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let measured = try #require(controller.targetSize)
        #expect(measured.width == 240 && measured.height > 40 && controller.popover.contentSize == measured)
        controller.popoverDidShow(Notification(name: NSPopover.didShowNotification, object: controller.popover))
        let size = CGSize(width: 240, height: 180)
        controller.report(size, for: controller.popover)
        #expect(controller.targetSize == size && controller.popover.contentSize == size)
    }

    @Test("Inert light and dark full rows fit the existing panel width")
    func layouts() throws {
        let now = Self.now
        for scheme in [ColorScheme.light, .dark] {
            let content = VStack(alignment: .leading, spacing: 16) {
                ForEach([300, 10_080], id: \.self) { minutes in
                    let w = UsageWindow(durationMinutes: minutes, usedPercent: 35, resetsAt: now.addingTimeInterval(Double(minutes) * 30), observedAt: now)
                    UsageWindowRow(account: "Long account nickname", item: UsageWindowItem(id: "\(minutes)", label: minutes == 300 ? "5 hours" : "Weekly", window: w, retainedAge: nil), now: now, slot: "codex2")
                }
                UsageWindowRow(account: "Claude", item: UsageWindowItem(id: "model", label: "Long model name · weekly", window: UsageWindow(durationMinutes: 10_080, usedPercent: 90, resetsAt: now.addingTimeInterval(302_400), observedAt: now), retainedAge: nil, modelID: "model"), now: now, provider: "claude", slot: "claude")
            }
            .padding(16).frame(width: PanelView.width)
            .environment(\.colorScheme, scheme)
            .background(scheme == .dark ? Color(white: 0.12) : Color.white)
            let size = try hosted(content, name: "rows-\(scheme)")
            #expect(size.width == 380 && size.height > 120 && size.height < 230)
        }
        let model = ClaudeModelWindow(id: "model", displayName: "Model", window: UsageWindow(durationMinutes: 10_080, usedPercent: 30, resetsAt: now.addingTimeInterval(302_400), observedAt: now))
        #expect(ClaudeModelLimitsPresentation.resolve(.textOnly, models: [model]) == .textOnly(count: 1))
        #expect(ClaudeModelLimitsPresentation.resolve(.automatic, models: [model]) == .fullBars([model]))
    }
}
