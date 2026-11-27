import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Vigil

private let base = Date(timeIntervalSince1970: 1_800_000_000)

private func slot(
    _ identity: MenuBarSlot.Identity, provider: MenuBarProvider = .codex, tag: String? = "1", account: String = "Codex",
    model: String? = nil, value: String = "9%", degraded: Bool = false,
    field: MenuBarSlot.WindowField = .short
) -> MenuBarSlot {
    MenuBarSlot(identity: identity, selections: [MenuBarLimit(.codex, .highest)], provider: provider, tag: tag, accountText: account,
                modelName: model, valueText: value, percent: value == "—" ? nil : 1, degraded: degraded, windowField: field)
}

private func presentation(
    _ slots: [MenuBarSlot], symbol: String = "bolt.fill", count: String? = nil, labels: MenuBarLabelStyle = .marksAndTags
) -> MenuBarPresentation {
    MenuBarPresentation(aggregate: .working, symbolName: symbol, count: count, slots: slots, labels: labels,
                        tooltip: "", accessibilityValue: "")
}

@MainActor
@Suite("Menu bar layout")
struct MenuBarLayoutTests {
    private func length(_ p: MenuBarPresentation) -> CGFloat { MenuBarImageRenderer.length(for: p) }

    @Test("The weekly marker follows the measured value, with any badge, and only on weekly slots")
    func weeklyMarkLayout() throws {
        let r = MenuBarImageRenderer.self
        let mark = r.limitMarkerGap + r.limitSymbolSize
        #expect(mark > 1)
        for labels in MenuBarLabelStyle.allCases {
            var badged = slot(.window(.claude2, .weekly), provider: .claude, tag: "2", account: "Claude 2", value: "3%")
            var star = badged; star.tag = nil; star.tagSymbol = "star.fill"
            let fiveHour = slot(.window(.claude2, .fiveHour), provider: .claude, tag: "2", account: "Claude 2", value: "3%")
            #expect(r.markerWidth(nil) == 0)
            for s in [badged, star] {
                #expect(r.slotWidth(s, labels) == r.labelWidth(s, labels) + r.fieldGap + r.measure("3%", r.metrics.valueFont))
                #expect(r.slotWidth(s, labels, limitMarker: .weekly) == r.slotWidth(s, labels) + mark)
                var p = presentation([s], labels: labels); p.showsStatus = false
                p.weeklyMarker = true
                #expect(length(p) == ceil(r.slotWidth(s, labels, limitMarker: .weekly)) + 2 * r.padding)
                let image = r.image(for: p, height: 22) { _, rect in NSBezierPath(rect: rect).fill() }
                #expect(image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil)
            }
            #expect(r.slotWidth(badged, labels, limitMarker: .weekly) - r.slotWidth(fiveHour, labels) == mark)
            // A named model row keeps its duration marker independently of the name.
            badged.identity = .window(.claude2, .model("opus")); badged.modelName = "Opus"
            #expect(badged.markKind == .weekly)
        }
    }

    @Test("Badges: default renders as today; text and symbol badges take their own width")
    func badgeWidths() throws {
        let base = slot(.window(.codex, .fiveHour), tag: "1")
        var none = base; none.tag = nil
        var wide = base; wide.tag = "WW"
        var star = base; star.tag = nil; star.tagSymbol = "star.fill"
        let mark = MenuBarImageRenderer.markSize, tag = MenuBarImageRenderer.metrics.tagWidth
        for marker in MenuBarCodexMarker.allCases {
            #expect(MenuBarImageRenderer.labelWidth(none, .marksAndTags, marker) == mark)
            #expect(MenuBarImageRenderer.labelWidth(wide, .marksAndTags, marker) > MenuBarImageRenderer.labelWidth(base, .marksAndTags, marker))
            #expect(MenuBarImageRenderer.labelWidth(star, .marksAndTags, marker) > mark)
        }
        #expect(MenuBarImageRenderer.labelWidth(base, .marksAndTags, .subscript) == mark + 1 + tag)
        #expect(MenuBarImageRenderer.labelWidth(star, .marksAndTags, .subscript) == mark + 1 + MenuBarImageRenderer.badgeSymbolSize)
        // A typed digit takes the default tag width; a letter may be wider, never narrower.
        var digit = base; digit.tag = "2"
        var letter = base; letter.tag = "W"
        #expect(MenuBarImageRenderer.labelWidth(digit, .marksAndTags) == MenuBarImageRenderer.labelWidth(base, .marksAndTags))
        #expect(MenuBarImageRenderer.labelWidth(letter, .marksAndTags) >= MenuBarImageRenderer.labelWidth(base, .marksAndTags))

        // Default preferences draw exactly today's slots.
        let today = presentation([base, slot(.window(.codex2, .fiveHour), tag: "2", account: "Codex 2")])
        var explicit = today
        explicit.slots = explicit.slots.map { var s = $0; s.tagSymbol = nil; return s }
        func png(_ p: MenuBarPresentation) throws -> Data {
            let image = MenuBarImageRenderer.image(for: p, height: 22) { _, rect in NSBezierPath(rect: rect).fill() }
            return try #require(image.tiffRepresentation)
        }
        #expect(try png(today) == png(explicit))
        #expect(try png(today) != png(presentation([star, slot(.window(.codex2, .fiveHour), tag: "2", account: "Codex 2")])))
        for marker in MenuBarCodexMarker.allCases {
            var custom = presentation([letter, star, none, wide])
            custom.codexMarker = marker
            let image = MenuBarImageRenderer.image(for: custom, height: 22)
            let scaled = NSImage(size: NSSize(width: image.size.width * 4, height: 88), flipped: false) { rect in
                NSColor.white.setFill(); rect.fill()
                image.draw(in: rect)
                return true
            }
            _ = try clarityPNG(Image(nsImage: scaled), "menubar-badges-\(marker)")
        }
    }

    @Test("All four glyphs reserve the same artwork slot")
    func glyphs() {
        let lengths = ["exclamationmark.circle.fill", "bolt.fill", "questionmark.circle", "flame"]
            .map { length(presentation([], symbol: $0)) }
        #expect(Set(lengths).count == 1)
    }

    @Test("Same-digit values, tags, windows and winner switches keep a fresh slot's width")
    func slotStability() {
        let digit = MenuBarImageRenderer.measure("10%", MenuBarImageRenderer.metrics.valueFont)
            - MenuBarImageRenderer.measure("9%", MenuBarImageRenderer.metrics.valueFont)
        #expect(digit > 0)
        for labels in MenuBarLabelStyle.allCases {
            let variants = [
                slot(.window(.codex, .fiveHour), value: "10%"),
                slot(.window(.codex, .fiveHour), value: "99%"),
                slot(.window(.codex, .weekly), value: "42%"),
                slot(.window(.codex2, .weekly), tag: "2", account: "Codex 2", value: "81%"),
            ]
            let lengths = variants.map { length(presentation([$0], labels: labels)) }
            // Weekly slots add only the small calendar.
            let mark = MenuBarImageRenderer.markerWidth(.weekly)
            #expect(mark > 0)
            #expect(Set(lengths.prefix(2)).count == 1 && Set(lengths.suffix(2)).count == 1, "\(labels) \(lengths)")
            #expect(lengths[2] - lengths[0] == mark, "\(labels)")
            // A single digit takes one digit less, never a reserved two-digit field (B48).
            let single = length(presentation([slot(.window(.codex, .fiveHour), value: "9%")], labels: labels))
            #expect(lengths[0] - single == digit, "\(labels)")
        }
        // Freshness dims the value without changing geometry.
        let fresh = length(presentation([slot(.window(.codex, .fiveHour))]))
        #expect(length(presentation([slot(.window(.codex, .fiveHour), degraded: true)])) == fresh)
        #expect(length(presentation([slot(.window(.codex, .fiveHour), value: "100%")])) > fresh)
    }

    @Test("The last value ends at its text: no spare space before the next menu-bar item (B48)")
    func trailingEdge() {
        for labels in MenuBarLabelStyle.allCases {
            let last = slot(.window(.claude, .fiveHour), provider: .claude, tag: nil, account: "Claude", value: "3%")
            var p = presentation([slot(.window(.codex, .fiveHour), value: "14%"), last], labels: labels)
            p.showsStatus = false
            let m = MenuBarImageRenderer.self
            let first = m.slotWidth(p.slots[0], labels, p.codexMarker)
            let expected = first + m.slotGap + m.labelWidth(last, labels, p.codexMarker) + m.fieldGap
                + m.measure("3%", m.metrics.valueFont)
            #expect(length(p) == ceil(expected) + 2 * m.padding, "\(labels)")
            #expect(m.valueWidth(last) == m.measure("3%", m.metrics.valueFont))
        }
    }

    @Test("Compact: the default two-slot readout stays small")
    func compact() {
        let two = presentation([
            slot(.window(.codex2, .weekly), tag: "2", value: "81%"),
            slot(.window(.claude, .weekly), provider: .claude, tag: nil, value: "92%"),
        ])
        #expect(length(two) < 185, "\(length(two))")
    }

    @Test("A Claude model name is capped, never wider than its bounded field")
    func modelField() {
        let short = slot(.window(.claude, .model("opus")), provider: .claude, tag: nil, account: "Claude",
                         model: "Opus", field: .model)
        let long = slot(.window(.claude, .model("x")), provider: .claude, tag: nil, account: "Claude",
                        model: String(repeating: "Extraordinarily long model ", count: 4), field: .model)
        let longer = slot(.window(.claude, .model("y")), provider: .claude, tag: nil, account: "Claude",
                          model: String(repeating: "Even longer model name ", count: 8), field: .model)
        #expect(length(presentation([long])) == length(presentation([longer])))
        #expect(length(presentation([short])) < length(presentation([long])))
    }

    @Test("Waiting badge width is the same for 2 and 99+; appearing is a membership change")
    func badge() {
        #expect(length(presentation([], count: "2")) == length(presentation([], count: "99+")))
        #expect(length(presentation([], count: "2")) > length(presentation([])))
    }

    @Test("Membership and configuration changes are measured separately")
    func membership() {
        let one = presentation([slot(.window(.codex, .fiveHour))])
        let two = presentation([slot(.window(.codex, .fiveHour)), slot(.window(.claude, .weekly), provider: .claude, tag: nil)])
        #expect(length(two) > length(one))
        #expect(length(one) > length(presentation([])))
        #expect(length(presentation([slot(.window(.codex, .fiveHour))], labels: .plainText)) != length(one))
    }

    @Test("Formatter output keeps width across polls when the distinct slot set is unchanged")
    func formatterStability() {
        func account(_ ref: AccountRef, _ fiveHour: Double?, _ weekly: Double?, stale: Bool = false) -> MenuBarAccountInput {
            var windows: [MenuBarWindowInput] = []
            if let fiveHour { windows.append(MenuBarWindowInput(kind: .fiveHour, window: UsageWindow(durationMinutes: 300, usedPercent: fiveHour, resetsAt: nil, observedAt: base))) }
            if let weekly { windows.append(MenuBarWindowInput(kind: .weekly, window: UsageWindow(durationMinutes: 10_080, usedPercent: weekly, resetsAt: nil, observedAt: base))) }
            return MenuBarAccountInput(account: ref, accountStale: stale, age: 10, receivedAt: base, windows: windows)
        }
        func resolved(_ codex: MenuBarAccountInput, _ codex2: MenuBarAccountInput, aggregate: AggregateState = .working) -> CGFloat {
            let input = MenuBarInput(
                aggregate: aggregate, counts: AttentionCounts(working: 1, waiting: 0, unknown: 0),
                codex: codex, codex2: codex2, claude: MenuBarAccountInput(account: .claude, availability: .notSetUp),
                preferences: MenuBarPreferences(mode: .both, limits: MenuBarLimit.migrate(["tightest"]), showUsage: .always),
                now: base)
            return length(MenuBarReadoutFormatter.resolve(input))
        }
        let lengths = [
            resolved(account(.codex, 10, 5), account(.codex2, nil, 13)),
            resolved(account(.codex, 42, 5), account(.codex2, nil, 13)),
            resolved(account(.codex, 10, 5), account(.codex2, nil, 99)),
            resolved(account(.codex, 10, 5, stale: true), account(.codex2, nil, 13)),
        ]
        #expect(Set(lengths).count == 1, "\(lengths)")
        // A winner switch to weekly adds only the small calendar.
        let weekly = resolved(account(.codex, 10, 99), account(.codex2, nil, 99))
        #expect(weekly - lengths[0] == MenuBarImageRenderer.markerWidth(.weekly))
        // Crossing 9% → 10% widens by exactly one digit (B48).
        let digit = MenuBarImageRenderer.measure("10%", MenuBarImageRenderer.metrics.valueFont)
            - MenuBarImageRenderer.measure("9%", MenuBarImageRenderer.metrics.valueFont)
        #expect(lengths[0] - resolved(account(.codex, 9, 5), account(.codex2, nil, 13)) == digit)
    }

    @Test("Rendered image is a template sized to the content")
    func image() {
        let p = presentation([slot(.window(.codex, .fiveHour))], count: "3")
        let image = MenuBarImageRenderer.image(for: p, height: 24)
        #expect(image.isTemplate)
        #expect(image.size.height == 24)
        #expect(image.size.width + 2 * MenuBarImageRenderer.padding == length(p))
        #expect(image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil)
    }
}

// MARK: - Presenter wiring

private final class PresenterStorage: SettingsStorage {
    static func upgraded() -> PresenterStorage {
        let storage = PresenterStorage()
        storage.values["pollInterval"] = 2.0
        return storage
    }
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func record() { lock.withLock { count += 1 } }
    var calls: Int { lock.withLock { count } }
}

private final class PresenterClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock().now
    private var date = base
    func instantNow() -> ContinuousClock.Instant { lock.withLock { instant } }
    func dateNow() -> Date { lock.withLock { date } }
    func advance(_ seconds: Int) { lock.withLock { instant += .seconds(seconds); date += TimeInterval(seconds) } }
}

@MainActor
@Suite("Menu bar presenter")
struct MenuBarPresenterTests {
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func fixture(_ log: ProbeLog, _ clock: PresenterClock, percent: Double = 20) -> (MenuBarPresenter, CodexUsageStore, ClaudeUsageStore, SettingsStore) {
        let threads = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
        )
        let codex = CodexUsageStore(clock: clock.instantNow, wallClock: clock.dateNow, probe: { _ in
            log.record()
            let at = clock.dateNow()
            return CodexUsageSnapshot(limitID: "codex",
                                      fiveHour: UsageWindow(durationMinutes: 300, usedPercent: percent, resetsAt: nil, observedAt: at),
                                      weekly: nil, receivedAt: at)
        }, homeCheck: { _ in true })
        let claude = ClaudeUsageStore(clock: clock.instantNow, wallClock: clock.dateNow, probe: {
            log.record()
            throw ClaudeUsageError.loginRequired
        }, setupCheck: { .init(configExists: false, executableExists: false) })
        let settings = SettingsStore(storage: PresenterStorage.upgraded(), threadStore: threads, codexStore: codex, claudeStore: claude)
        let presenter = MenuBarPresenter(threads: threads, codex: codex, claude: claude, settings: settings,
                                         now: clock.dateNow, scheduleTick: false)
        return (presenter, codex, claude, settings)
    }

    @Test("Store and setting changes coalesce into one update with current values")
    func coalesced() async {
        let log = ProbeLog(), clock = PresenterClock()
        let (presenter, codex, claude, settings) = fixture(log, clock, percent: 81)
        defer { settings.threadStore.stop() }
        var updates: [MenuBarPresentation] = []
        presenter.onChange = { updates.append($0) }
        presenter.start()
        codex.start(scheduleTimer: false)
        await settle()
        updates.removeAll()
        settings.menuBarMode = .both
        settings.menuBarLimits = MenuBarLimit.migrate(["codexFiveHour"])
        settings.menuBarShowUsage = .always
        #expect(updates.isEmpty)
        await settle()
        #expect(updates.count == 1)
        #expect(presenter.presentation.slots.map(\.valueText) == ["81%"])
        codex.stop()
        claude.stop()
        presenter.stop()
    }

    @Test("Claude 2 is omitted while off and appears tagged 2 once its store reads")
    func claude2Presenter() async {
        let log = ProbeLog(), clock = PresenterClock()
        let (_, codex, claude, base) = fixture(log, clock)
        defer { base.threadStore.stop() }
        let second = ClaudeUsageStore(account: .claude2, clock: clock.instantNow, wallClock: clock.dateNow, probe: {
            log.record()
            let at = clock.dateNow()
            return ClaudeUsageReading(
                fiveHour: .value(UsageWindow(durationMinutes: 300, usedPercent: 42, resetsAt: nil, observedAt: at)),
                weekly: .notReported, modelScoped: [], legacyModels: [:], account: ClaudeAccountInfo(email: "b@example.test"),
                subscriptionType: "max", receivedAt: at, claudeVersion: "2.1.311")
        }, setupCheck: { .init(configExists: true) })
        let settings = SettingsStore(storage: PresenterStorage.upgraded(), threadStore: base.threadStore, codexStore: codex,
                                     claudeStore: claude, claude2Store: second)
        settings.menuBarMode = .usage
        settings.menuBarLimits = [MenuBarLimit(.claude2, .window(.fiveHour)): nil]
        let presenter = MenuBarPresenter(threads: base.threadStore, codex: codex, claude: claude, settings: settings,
                                         now: clock.dateNow, scheduleTick: false)
        presenter.start()
        second.start(scheduleTimer: false)
        await settle()
        #expect(log.calls == 0)
        #expect(presenter.presentation.slots.isEmpty && !presenter.presentation.tooltip.contains("Claude 2"))

        settings.claude2Enabled = true
        await settle()
        #expect(log.calls == 1)
        #expect(presenter.presentation.slots.map(\.valueText) == ["42%"])
        #expect(presenter.presentation.slots.map(\.tag) == ["2"])
        #expect(presenter.presentation.tooltip.contains("\nClaude 2 · 5h 42%"))

        settings.claude2Enabled = false
        await settle()
        #expect(presenter.presentation.slots.isEmpty)
        second.stop()
        presenter.stop()
    }

    @Test("Aging alone changes the display on tick without any probe; nickname reaches the tooltip")
    func tickWithoutProbe() async {
        let log = ProbeLog(), clock = PresenterClock()
        let (presenter, codex, claude, settings) = fixture(log, clock)
        defer { settings.threadStore.stop() }
        settings.menuBarMode = .both
        settings.menuBarLimits = MenuBarLimit.migrate(["codexFiveHour"])
        presenter.start()
        codex.start(scheduleTimer: false)
        await settle()
        let probes = log.calls
        settings.menuBarShowUsage = .atLeast75
        await settle()
        #expect(presenter.presentation.slots.isEmpty)
        clock.advance(620)
        presenter.tick()
        #expect(presenter.presentation.slots.map(\.valueText) == ["20%"])
        #expect(presenter.presentation.slots.first?.degraded == true)
        settings.setNickname("Home", for: .codex)
        await settle()
        #expect(presenter.presentation.tooltip.contains("Codex · Home"))
        #expect(presenter.presentation.slots.first?.tag == "1")
        for _ in 0..<5 { presenter.tick() }
        #expect(log.calls == probes)
        codex.stop()
        claude.stop()
        presenter.stop()
    }

    @Test("Account marker updates presentation without refreshing providers")
    func markerSubscriptions() async {
        let log = ProbeLog(), clock = PresenterClock()
        let (presenter, codex, claude, settings) = fixture(log, clock)
        defer { settings.threadStore.stop() }
        settings.menuBarLimits = MenuBarLimit.migrate(["tightest"])
        presenter.start()
        codex.start(scheduleTimer: false)
        claude.start(scheduleTimer: false)
        await settle()
        let calls = log.calls
        #expect(presenter.presentation.slots.count == 2)
        settings.menuBarCodexMarker = .badge
        await settle()
        #expect(presenter.presentation.codexMarker == .badge)
        settings.menuBarFiveHourMarker = true
        await settle()
        #expect(presenter.presentation.fiveHourMarker)
        settings.menuBarWeeklyMarker = false
        await settle()
        #expect(!presenter.presentation.weeklyMarker)
        settings.menuBarMarkerPosition = .centered
        await settle()
        #expect(presenter.presentation.markerPosition == .centered)
        settings.menuBarMarkerScope = .ownRule
        await settle()
        #expect(presenter.presentation.markerScope == .ownRule)
        #expect(presenter.presentation.slots.allSatisfy { presenter.presentation.limitMarker(for: $0) == nil })
        settings.menuBarMarkerScope = .allLimits
        await settle()
        #expect(presenter.presentation.markerScope == .allLimits)
        #expect(log.calls == calls)
        presenter.stop()
        codex.stop()
        claude.stop()
    }

    @Test("Stopping cancels subscriptions and the tick timer")
    func stopCancels() async {
        let log = ProbeLog(), clock = PresenterClock()
        let (_, codex, claude, settings) = fixture(log, clock)
        defer { settings.threadStore.stop() }
        let threads = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-test"),
                                  powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
                                  batteryMonitor: BatteryMonitor(reader: { nil }),
                                  closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }))
        let ticking = MenuBarPresenter(threads: threads, codex: codex, claude: claude, settings: settings, now: clock.dateNow)
        var updates = 0
        ticking.onChange = { _ in updates += 1 }
        ticking.start()
        #expect(ticking.isTicking)
        ticking.stop()
        #expect(!ticking.isTicking)
        settings.menuBarMode = .both
        settings.menuBarShowUsage = .always
        await settle()
        #expect(updates == 0)
    }
}

extension MenuBarLayoutTests {
    @Test("Both marker variants and fresh/stale widths render inert fixtures")
    func shippingArtworkFixtures() throws {
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/settings-clarity")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for marker in MenuBarCodexMarker.allCases {
            for labels in MenuBarLabelStyle.allCases {
                let fiveHour = MenuBarSlot(identity: .window(.codex, .fiveHour), selections: [MenuBarLimit(.codex, .highest)], provider: .codex,
                                           tag: "1", accountText: "Codex", modelName: nil, valueText: "10%",
                                           percent: 10, degraded: false, windowField: .compact)
                var weekly = fiveHour
                weekly.identity = .window(.codex2, .weekly)
                weekly.tag = "2"
                weekly.accountText = "Codex 2"
                var claude = fiveHour
                claude.identity = .window(.claude, .fiveHour)
                claude.provider = .claude
                claude.tag = nil
                claude.accountText = "Claude"
                claude.valueText = "36%"
                var p = presentation([fiveHour, weekly, claude], labels: labels)
                p.codexMarker = marker
                let fresh = length(p)
                p.slots[0].degraded = true
                #expect(length(p) == fresh)
                #expect(MenuBarImageRenderer.windowWidth(fiveHour) == 0)
                #expect(MenuBarImageRenderer.windowWidth(weekly) == 0)
                for scale in [1.0, 2.0] {
                    for dark in [false, true] {
                        let source = MenuBarImageRenderer.image(for: p, height: 24)
                        let renderer = ImageRenderer(content: Image(nsImage: source).renderingMode(.template)
                            .foregroundStyle(dark ? Color.white : Color.black).padding(8)
                            .background(dark ? Color(white: 0.12) : Color(white: 0.92)))
                        renderer.scale = scale
                        let image = try #require(renderer.nsImage)
                        let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
                        let png = try #require(bitmap.representation(using: .png, properties: [:]))
                        try png.write(to: output.appendingPathComponent("bar-\(marker)-\(labels)-\(scale)-\(dark).png"))
                    }
                }
            }
        }
    }
}

extension MenuBarLayoutTests {
    @Test("One measured separator, no hidden glyph/count width, and equal notch tags save five points")
    func ui3Geometry() {
        let slots = [slot(.window(.codex, .fiveHour)), slot(.window(.codex2, .weekly), tag: "2")]
        var p = presentation(slots, count: "99+")
        let slotWidths = slots.reduce(CGFloat.zero) { $0 + MenuBarImageRenderer.slotWidth($1, p.labels, p.codexMarker, limitMarker: p.limitMarker(for: $1)) }
        let m = MenuBarImageRenderer.metrics
        #expect(length(p) == ceil(16 + m.countWidth + m.separatorWidth + slotWidths + 8) + 2 * MenuBarImageRenderer.padding)
        p.showsStatus = false
        #expect(length(p) == ceil(slotWidths + 8) + 2 * MenuBarImageRenderer.padding)
        p.count = nil
        #expect(length(p) == ceil(slotWidths + 8) + 2 * MenuBarImageRenderer.padding)
        for tag in ["1", "2"] {
            let s = slot(.window(.codex, .fiveHour), tag: tag)
            #expect(MenuBarImageRenderer.labelWidth(s, .marksAndTags, .subscript)
                - MenuBarImageRenderer.labelWidth(s, .marksAndTags, .badge) == 5)
            #expect(MenuBarImageRenderer.labelWidth(s, .plainText, .subscript)
                == MenuBarImageRenderer.labelWidth(s, .plainText, .badge))
        }
        let claude = slot(.window(.claude, .weekly), provider: .claude, tag: nil)
        #expect(MenuBarImageRenderer.labelWidth(claude, .marksAndTags, .subscript)
            == MenuBarImageRenderer.labelWidth(claude, .marksAndTags, .badge))
        p.slots = []; p.showsStatus = true
        #expect(length(p) == 16 + 2 * MenuBarImageRenderer.padding)
    }
}

extension MenuBarLayoutTests {
    @Test("Markers take a 10 pt box after a 1 pt gap; the position never changes the width")
    func limitMarkerWidths() {
        let r = MenuBarImageRenderer.self
        #expect(r.markerWidth(nil) == 0)
        for marker in [MenuBarLimitMarker.fiveHour, .weekly] {
            #expect(r.markerSymbol(marker) != nil)
            #expect(r.markerWidth(marker) == 11)
        }
        #expect([MenuBarLimitMarker.fiveHour, .weekly].map(\.symbol) == ["clock", "calendar"])
        let s = slot(.window(.codex, .weekly), value: "42%")
        var p = presentation([s]); p.showsStatus = false; p.weeklyMarker = false
        let bare = length(p)
        p.weeklyMarker = true
        let inline = length(p)
        p.markerPosition = .centered
        #expect(length(p) == inline)
        #expect(inline - bare == 11)
    }

    @Test("Inline keeps the 3 pt drop; centered shares the row midline; both stay inside the 10 pt box")
    func limitMarkerVerticalOrigin() throws {
        let r = MenuBarImageRenderer.self
        for height in [22.0, 24.0] as [CGFloat] {
            for marker in [MenuBarLimitMarker.fiveHour, .weekly] {
                let natural = try #require(r.markerSymbol(marker)).size
                let centered = r.markerRect(symbolSize: natural, x: 100, height: height, position: .centered)
                let inline = r.markerRect(symbolSize: natural, x: 100, height: height, position: .inline)
                #expect(abs(centered.midY - height / 2) < 1e-9)
                #expect(abs(inline.midY - (height / 2 - 3)) < 1e-9)
                #expect(inline.size == centered.size && inline.minX == centered.minX)
                #expect(centered.width <= 10 && centered.height <= 10 && max(centered.width, centered.height) == 10)
                #expect(abs(centered.midX - 105) < 1e-9)
                #expect(centered.minY >= 0 && centered.maxY <= height)
            }
        }
    }
}


extension MenuBarLayoutTests {
    @Test("Own-rule scope removes the marker's width and drawing for Default rows")
    func markerScopeLayout() throws {
        let limit = MenuBarLimit(.claude2, .window(.weekly))
        var weekly = slot(.window(.claude2, .weekly), provider: .claude, tag: "2", account: "Claude 2", value: "3%")
        weekly.selections = [limit]
        var p = presentation([weekly]); p.showsStatus = false
        func pixels(_ p: MenuBarPresentation) throws -> Data {
            try #require(MenuBarImageRenderer.image(for: p, height: 22).tiffRepresentation)
        }
        let allWidth = length(p), allPixels = try pixels(p)
        p.markerScope = .ownRule
        let hiddenWidth = length(p), hiddenPixels = try pixels(p)
        #expect(allWidth - hiddenWidth == MenuBarImageRenderer.markerWidth(.weekly))
        #expect(allPixels != hiddenPixels)
        p.weeklyMarker = false
        #expect(try pixels(p) == hiddenPixels)
        p.weeklyMarker = true
        p.ownRuleLimits = [limit]
        #expect(length(p) == allWidth)
        #expect(try pixels(p) == allPixels)
    }
}
