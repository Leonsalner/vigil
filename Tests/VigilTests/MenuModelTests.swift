import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Vigil

@MainActor
@Suite("Menu model")
struct MenuModelTests {
    @Test("Gear option labels match the round 14 copy")
    func gearLabels() {
        #expect(ThreadStore.availableAfterAgentsStop.map(MenuLabels.minutes) == ["1 min", "5 min", "15 min", "30 min"])
        #expect(ThreadStore.availableUnknownRetry.map(MenuLabels.minutes) == ["2 min", "10 min", "30 min"])
        #expect(ThreadStore.availableBatteryThresholds.map(MenuLabels.percent) == ["5%", "10%", "20%", "30%", "50%"])
        #expect(LowBatteryMode.all.map(MenuLabels.lowBatteryMode) == ["Off", "With Low Power Mode", "On battery", "Below 20%", "Below 30%", "Below 40%"])
        #expect(LowBatteryCustom.availablePollIntervals.map(MenuLabels.seconds) == ["5 s", "10 s", "30 s", "60 s"])
        #expect(LowBatteryCustom.availableUsageCadences.map(MenuLabels.minutes) == ["5 min", "15 min", "30 min", "1 hour"])
        #expect(LowBatteryCustom.availableGraceCaps.map(MenuLabels.minutes) == ["1 min", "2 min", "5 min"])
        #expect(ThreadStore.availableIntervals.map(MenuLabels.seconds) == ["1 s", "2 s", "5 s", "10 s", "15 s", "30 s"])
        #expect(SettingsStore.availableUsageCadences.map(MenuLabels.every) == ["Every 5 min", "Every 10 min", "Every 15 min", "Every 30 min"])
    }

    @Test("Timed hold takes the supplied duration at selection time")
    func rightNowHold() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(RightNowHold.timed(900).hold(now: now) == .until(now.addingTimeInterval(900)))
        #expect(RightNowHold.automatic.hold(now: now) == .automatic)
        #expect(RightNowHold.untilDismissed.hold(now: now) == .untilDismissed)
        #expect(RightNowHold.timed(900).label == "For 15 min")
    }

    @Test("A clock-time choice holds until the next such time and reads in the locale's clock")
    func untilClock() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        let choice = RightNowHold.untilClock(hour: 10, minute: 30)
        let early = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 9)))
        let late = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 10, minute: 30)))
        #expect(choice.hold(now: early, calendar: calendar) == .until(early.addingTimeInterval(5_400)))
        // Already 10:30: tomorrow.
        #expect(choice.hold(now: late, calendar: calendar) == .until(late.addingTimeInterval(86_400)))
        #expect(choice.label(calendar: calendar, locale: Locale(identifier: "en_GB")) == "Until 10:30")
        #expect(RightNowHold.untilClock(hour: 9, minute: 5).label(calendar: calendar, locale: Locale(identifier: "en_GB")) == "Until 9:05")
        #expect(HoldMinutes.untilText(late.addingTimeInterval(86_400), now: late, calendar: calendar, locale: Locale(identifier: "en_GB")) == "Until tomorrow 10:30")
    }

    @Test("A clock-time choice on daylight-saving nights keeps Foundation's next-time result")
    func untilClockDaylightSaving() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        let choice = RightNowHold.untilClock(hour: 2, minute: 30)
        // Spring forward: 02:00–03:00 is skipped, so 01:55 CET holds until 03:00 CEST, 5 min later.
        let spring = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 29, hour: 1, minute: 55)))
        #expect(choice.hold(now: spring, calendar: calendar) == .until(spring.addingTimeInterval(300)))
        #expect(spring.addingTimeInterval(300) == Date(timeIntervalSince1970: 1_774_746_000))
        // Fall back: 02:00–03:00 repeats, so 01:55 CEST holds until the first 02:30 (CEST), 35 min later.
        let autumn = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 25, hour: 1, minute: 55)))
        #expect(choice.hold(now: autumn, calendar: calendar) == .until(autumn.addingTimeInterval(2_100)))
        #expect(autumn.addingTimeInterval(2_100) == Date(timeIntervalSince1970: 1_792_888_200))
    }

    @Test("Presets save as minutes or a 24-hour time; anything else is refused")
    func presetStorage() {
        #expect(RightNowHold.timed(1_800).stored == "30")
        #expect(RightNowHold.untilClock(hour: 9, minute: 5).stored == "9:05")
        #expect(RightNowHold.untilDismissed.stored == nil && RightNowHold.automatic.stored == nil)
        #expect(RightNowHold(stored: "30") == .timed(1_800))
        #expect(RightNowHold(stored: "9:05") == .untilClock(hour: 9, minute: 5))
        #expect(RightNowHold(stored: "23:59") == .untilClock(hour: 23, minute: 59))
        for text in ["", "0", "1441", "24:00", "10:60", "10:", ":30", "1:2:3", "-1:30", "ten", "10.5"] {
            #expect(RightNowHold(stored: text) == nil, "\(text)")
        }
    }

    @Test("The shared entry reads minutes or the picked time")
    func holdEntryChoice() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        let time = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 22, minute: 15, second: 40)))
        #expect(HoldEntry.choice(until: false, text: "45", time: time, calendar: calendar) == .timed(2_700))
        #expect(HoldEntry.choice(until: false, text: "0", time: time, calendar: calendar) == nil)
        #expect(HoldEntry.choice(until: true, text: "junk", time: time, calendar: calendar) == .untilClock(hour: 22, minute: 15))
        let next = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 23)))
        #expect(HoldEntry.startTime(now: time, calendar: calendar) == next)
    }

    @Test("Custom duration rejects invalid input and starts only from whole minutes 1–1440")
    func customDuration() {
        for text in ["", " ", "0", "1441", "1.5", "-1", "15m", "+15"] {
            #expect(HoldMinutes.parse(text) == nil)
        }
        #expect(HoldMinutes.parse(" 1440 ") == 1440)
        #expect(HoldMinutes.parse("1") == 1)
        let now = Date()
        #expect(HoldMinutes.hold(text: "invalid", now: now) == nil)
        #expect(HoldMinutes.hold(text: "0", now: now) == nil)
        #expect(HoldMinutes.hold(text: "1441", now: now) == nil)
        #expect(HoldMinutes.hold(text: "15", now: now) == .until(now.addingTimeInterval(900)))
        #expect(HoldMinutes.hold(text: "1440", now: now) == .until(now.addingTimeInterval(86_400)))
    }

    @Test("Custom duration stepper moves by 15 within 1–1440")
    func customDurationStepper() {
        #expect(HoldMinutes.stepped("", up: true) == 15)
        #expect(HoldMinutes.stepped("", up: false) == 1)
        #expect(HoldMinutes.stepped("45", up: true) == 60)
        #expect(HoldMinutes.stepped("45", up: false) == 30)
        #expect(HoldMinutes.stepped("10", up: false) == 1)
        #expect(HoldMinutes.stepped("1430", up: true) == 1440)
        #expect(HoldMinutes.stepped("abc", up: true) == 15)
        #expect(HoldMinutes.stepped("1", up: true) == 15)
        #expect(HoldMinutes.stepped("16", up: true) == 30)
        #expect(HoldMinutes.stepped("20", up: false) == 15)
        #expect(HoldMinutes.stepped("1", up: false) == 1)
    }

    @Test("Custom duration end text names tomorrow when the hold crosses midnight")
    func customDurationEndText() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let gb = Locale(identifier: "en_GB")
        let morning = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 27, hour: 10)))
        let late = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 27, hour: 23, minute: 50)))
        #expect(HoldMinutes.endText(minutes: 30, now: morning, calendar: calendar, locale: gb) == "Until 10:30")
        #expect(HoldMinutes.endText(minutes: 15, now: late, calendar: calendar, locale: gb) == "Until tomorrow 0:05")
        #expect(HoldMinutes.endText(minutes: 1440, now: morning, calendar: calendar, locale: gb) == "Until tomorrow 10:00")
    }

    @Test("Custom duration row renders empty, valid and invalid entries")
    func customHoldRowRenders() throws {
        // The panel's real room for the row: its width less both insets and the text column's leading.
        let width = PanelView.width - 2 * PanelView.inset - PanelView.textLeading
        for (name, text) in [("empty", ""), ("valid", "45"), ("tomorrow", "1440"), ("invalid", "2000"), ("until", "")] {
            let row = CustomHoldRow(panelShown: false, until: name == "until", text: text, start: { _ in }, cancel: {})
                .frame(width: width)
            let size = try clarityHostedPNG(row, size: CGSize(width: PanelView.width, height: 90), name: "custom-hold-row-\(name)")
            #expect(size.width == PanelView.width)
            // One short row: it fits the panel width and stays compact.
            let fitting = NSHostingView(rootView: row).fittingSize
            #expect(fitting.height > 40 && fitting.height < 120)
            #expect(fitting.width <= PanelView.width)
        }
        // The hint shares the Cancel/Start line; the longest, a 12-hour time, still fits beside the buttons.
        let buttons = NSHostingView(rootView: HStack(spacing: 8) { Button("Cancel") {}; Button("Start") {} }.controlSize(.small).font(.callout)).fittingSize.width
        let hint = NSHostingView(rootView: Text("Until tomorrow 10:30 AM").font(.callout)).fittingSize.width
        #expect(hint + 2 * 8 + buttons <= width)
    }

    @Test("Nickname normalization trims, flattens, clips and treats empty as reset")
    func normalize() {
        #expect(AccountNickname.normalize("  Work \n") == "Work")
        #expect(AccountNickname.normalize("Per\nsonal") == "Per sonal")
        #expect(AccountNickname.normalize("a\tb") == "a b")
        #expect(AccountNickname.normalize("a\u{7}b") == "a b")
        // Zero-width joiner emoji are not control characters.
        #expect(AccountNickname.normalize("Work 🧑‍💻") == "Work 🧑‍💻")
        #expect(AccountNickname.normalize(" \n\t ") == nil)
        #expect(AccountNickname.normalize("") == nil)
        #expect(AccountNickname.normalize(String(repeating: "x", count: 30)) == String(repeating: "x", count: 24))
        // Clipping that ends on a space is trimmed again.
        #expect(AccountNickname.normalize(String(repeating: "x", count: 23) + " yz") == String(repeating: "x", count: 23))
    }

    @Test("Header labels use the capitalised default name when unset and provider plus nickname when set")
    func headerLabels() {
        #expect(AccountNickname.headerLabel(for: .codex, nickname: nil) == "Codex")
        #expect(AccountNickname.headerLabel(for: .codex2, nickname: "Work") == "Codex · Work")
        #expect(AccountNickname.headerLabel(for: .claude, nickname: nil) == "Claude")
        #expect(AccountNickname.headerLabel(for: .claude, nickname: "Me") == "Claude · Me")
        #expect(AccountNickname.headerLabel(for: .claude2, nickname: nil) == "Claude 2")
        #expect(AccountNickname.headerLabel(for: .claude2, nickname: "Home") == "Claude · Home")
        #expect(AccountRef.allCases == [.codex, .codex2, .claude, .claude2, .antigravity, .devin])
        #expect(AccountRef.allCases.map(\.defaultName) == ["Codex", "Codex 2", "Claude", "Claude 2", "Antigravity", "Devin"])
        #expect(AccountRef.allCases.map(\.rawValue) == ["codex", "codex2", "claude", "claude2", "antigravity", "devin"])
        #expect(AccountRef.allCases.map(\.provider) == [.codex, .codex, .claude, .claude, .antigravity, .devin])
        #expect(AccountRef(ClaudeAccountID.claude2) == .claude2 && AccountRef(rawValue: "claude2") == .claude2)
        #expect(AccountRef(CodexAccountID.codex) == .codex && AccountRef(CodexAccountID.codex2) == .codex2)
    }

    @Test func displayNameComparisonAndParity() {
        for account in AccountRef.allCases {
            for empty in [nil, "", "  "] as [String?] {
                #expect(AccountNickname.displayLabel(for: account, nickname: empty) == account.defaultName)
                #expect(MenuBarReadoutFormatter.accountHeading(.init(account: account, nickname: empty)) == account.defaultName)
            }
            let provider = account.provider.displayName
            let cases = [provider, account.rawValue, account.title, provider + " account 2", provider.lowercased() + " xyz"]
            for nickname in cases {
                let display = AccountNickname.displayLabel(for: account, nickname: nickname)
                #expect(display == AccountNickname.normalize(nickname))
                #expect(AccountNickname.headerLabel(for: account, nickname: nickname) == display)
                #expect(MenuBarReadoutFormatter.accountHeading(.init(account: account, nickname: nickname)) == display)
            }
            #expect(AccountNickname.displayLabel(for: account, nickname: "Work") == provider + " · Work")
            #expect(AccountNickname.displayLabel(for: account, nickname: "!!!") == provider + " · !!!")
            #expect(AccountNickname.displayLabel(for: account, nickname: "🧑‍💻") == provider + " · 🧑‍💻")
        }
        for nickname in ["codex1", "Codex 1", "Códex 2", "  Códex\t 2  ", "C.O.D.E.X", "codex xyz"] {
            #expect(AccountNickname.displayLabel(for: .codex2, nickname: nickname) == MenuBarText.sanitize(AccountNickname.normalize(nickname)!))
        }
        #expect(AccountNickname.displayLabel(for: .claude, nickname: "Fable") == "Claude · Fable")
        #expect(AccountNickname.displayLabel(for: .codex, nickname: "Work") == AccountNickname.displayLabel(for: .codex2, nickname: "Work"))
    }

    // MARK: 1.0d readout controls and the status item menu

    private final class Storage: SettingsStorage {
        static func upgraded() -> Storage {
            let storage = Storage()
            storage.values["pollInterval"] = 2.0
            return storage
        }
        var values: [String: Any] = [:]
        func object(forKey key: String) -> Any? { values[key] }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
    }

    private func fixture() -> (ThreadStore, SettingsStore, Storage) {
        let threads = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
        )
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: Date.init, probe: { _ in throw CodexUsageError.cancelled })
        let claude = ClaudeUsageStore(clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.cancelled })
        let storage = Storage.upgraded()
        return (threads, SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude), storage)
    }

    private func find(_ nodes: [MenuNode], _ path: String...) -> MenuNode? {
        var current = nodes
        var found: MenuNode?
        for title in path {
            found = current.first { $0.title == title }
            current = found?.children ?? []
        }
        return found
    }

    @Test("Menu bar settings retain every option and write their existing keys")
    func menuBarSettings() {
        let (_, settings, storage) = fixture()
        settings.toggle(MenuBarLimit(.codex, .window(.fiveHour)))
        settings.toggle(MenuBarLimit(.claude, .highest))
        #expect(storage.values["menuBarLimits"] as? [String: String]
            == ["codex2:fiveHour": "default", "claude:fiveHour": "default", "claude:highest": "default"])
        #expect(storage.values["menuBarUsageItems"] == nil)
        settings.menuBarMode = .both
        settings.menuBarShowUsage = .staleOrFailing
        settings.menuBarLabels = .plainText
        settings.menuBarWaitingCount = .off
        #expect(storage.values["menuBarMode"] as? String == "statusAndUsage")
        #expect(storage.values["menuBarShowUsage"] as? String == "staleOrFailing")
        #expect(storage.values["menuBarLabels"] as? String == "plainText")
        #expect(storage.values["menuBarWaitingCount"] as? String == "off")
        for show in MenuBarShowUsage.allCases {
            settings.menuBarShowUsage = show
            #expect(storage.values["menuBarShowUsage"] as? String == show.rawValue)
        }
    }

    @Test("Status item root: four rows, real Command shortcuts only there, no root values")
    func statusItemRoot() {
        let (threads, settings, _) = fixture()
        defer { threads.stop() }
        var refreshes = 0, quits = 0, opens = 0
        func tree(canRefresh: Bool = true) -> [MenuNode] {
            PanelMenus.statusItem(store: threads, settings: settings, canRefresh: canRefresh, refreshDisabledReason: "Ready in 15s",
                                  refresh: { refreshes += 1 }, openSettings: { opens += 1 }, custom: {}, quit: { quits += 1 })
        }
        let root = tree()
        #expect(refreshes == 0 && quits == 0)
        #expect(root.map { $0.title ?? "—" } == ["Keep awake", "Refresh usage", "Settings…", "Quit Vigil"])
        #expect(root.map(\.value) == [nil, nil, nil, nil])
        #expect(root.map(\.shortcut) == ["", "r", ",", "q"])
        func shortcuts(_ nodes: [MenuNode]) -> [String] {
            nodes.flatMap { [$0.shortcut].filter { !$0.isEmpty } + shortcuts($0.children) }
        }
        #expect(shortcuts(root[0].children).isEmpty && shortcuts(root[2].children).isEmpty)
        #expect(root[1].isEnabled)
        let disabled = tree(canRefresh: false)[1]
        #expect(!disabled.isEnabled)
        #expect(disabled.title == "Refresh usage")
        if case .item(_, _, _, _, _, let toolTip, _) = disabled { #expect(toolTip == "Ready in 15s") }

        let gear = PanelMenus.gear(openSettings: { opens += 1 }, quit: {})
        #expect(gear.map { $0.title ?? "—" } == ["Settings…", "—", "Quit Vigil"])
        #expect(gear.allSatisfy { $0.shortcut.isEmpty })
        let rightNow = PanelMenus.rightNow(store: threads,
                                          presets: SettingsStore.defaultHoldPresets, custom: {})
        #expect(root[0].children.map { $0.title ?? "—" } == rightNow.map { $0.title ?? "—" })
        find(tree(), "Settings…")?.perform()
        find(gear, "Settings…")?.perform()
        #expect(opens == 2)
        find(tree(), "Keep awake", "Until I dismiss")?.perform()
        #expect(threads.hold == .untilDismissed)
        #expect(find(tree(), "Keep awake", "When agents stop") == nil)
        find(tree(), "Refresh usage")?.perform()
        find(tree(), "Quit Vigil")?.perform()
        #expect(refreshes == 1 && quits == 1)
    }

    @Test("Built status menu: Command equivalents, disabled Refresh, no values in the root")
    func builtStatusMenu() {
        let (threads, settings, _) = fixture()
        defer { threads.stop() }
        let nodes = PanelMenus.statusItem(store: threads, settings: settings, canRefresh: false, refreshDisabledReason: "Refreshing",
                                          refresh: {}, openSettings: {}, custom: {}, quit: {})
        let menu = PanelMenuBuilder.menu(nodes)
        #expect(menu.items.map(\.title) == ["Keep awake", "Refresh usage", "Settings…", "Quit Vigil"])
        #expect(menu.items.map(\.keyEquivalent) == ["", "r", ",", "q"])
        #expect(menu.items[1].keyEquivalentModifierMask == .command && menu.items[3].keyEquivalentModifierMask == .command)
        #expect(!menu.items[1].isEnabled && menu.items[1].toolTip == "Refreshing")
        #expect(menu.items.allSatisfy { $0.attributedTitle == nil })
        #expect(menu.items[2].submenu == nil && menu.items[2].keyEquivalentModifierMask == .command)
    }

}

extension MenuModelTests {
    @Test("Preset duration labels take minutes and stay readable at hour boundaries")
    func holdDurations() {
        #expect([1, 15, 59, 60, 90, 120, 1440].map(MenuLabels.holdDuration)
            == ["1 min", "15 min", "59 min", "1 h", "1 h 30 min", "2 h", "24 h"])
    }
}
