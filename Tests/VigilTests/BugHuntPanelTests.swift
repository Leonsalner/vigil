import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import Testing
@testable import Vigil

/// B52 bug hunt: the panel, popover lifecycle, menus and the Settings window.
/// The findings were pinned as `withKnownIssue` tests; each fix removed its wrapper.
@MainActor
@Suite("Bug hunt: panel, popover and Settings")
struct BugHuntPanelTests {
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

    private final class Registrar: HotKeyRegistering {
        var registered: [PanelShortcut] = []
        func register(_ shortcut: PanelShortcut, action: @escaping @MainActor () -> Void) -> OSStatus {
            registered.append(shortcut)
            return noErr
        }
        func unregister() {}
    }

    private func settings() -> SettingsStore {
        let threads = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
        )
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: Date.init,
            probe: { _ in throw CodexUsageError.cancelled }, homeCheck: { _ in false })
        let claude = ClaudeUsageStore(clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.cancelled },
            setupCheck: { .init(configExists: false, executableExists: false) })
        return SettingsStore(storage: Storage.upgraded(), threadStore: threads, codexStore: codex, claudeStore: claude)
    }

    // MARK: - Global shortcut recording

    @Test("⌘-only and ⌘⇧-only are rejected with a hint; ⌘W and ⌘Q reach the window")
    func commandOnlyEditingShortcutHijacked() {
        for (code, letter) in [(13, "w"), (12, "q"), (8, "c"), (9, "v")] {
            for flags: NSEvent.ModifierFlags in [.command, [.command, .shift]] {
                let settings = settings()
                let registrar = Registrar()
                let controller = PanelShortcutController(settings: settings, registrar: registrar) {}
                controller.beginRecording()
                let taken = controller.record(keyCode: UInt32(code), flags: flags, key: letter)
                #expect(settings.panelShortcut == nil, "⌘\(letter.uppercased()) was accepted")
                #expect(registrar.registered.isEmpty, "⌘\(letter.uppercased()) was registered")
                #expect(controller.isRecording)
                // Plain ⌘W and ⌘Q are passed on (close, quit); the rest is swallowed with a hint.
                let passesThrough = flags == .command && (code == 13 || code == 12)
                #expect(taken != passesThrough)
                #expect(controller.recordingHint == (passesThrough ? nil : PanelShortcut.requirementHint))
                controller.stop()
            }
        }
        // ⌃ or ⌥ makes the same key acceptable, and the hint goes away.
        let settings = settings()
        let controller = PanelShortcutController(settings: settings, registrar: Registrar()) {}
        controller.beginRecording()
        controller.record(keyCode: 13, flags: .command, key: "w") // passes through, nothing recorded
        controller.record(keyCode: 8, flags: [.command, .shift], key: "c")
        #expect(controller.recordingHint != nil)
        controller.record(keyCode: 13, flags: [.command, .option], key: "w")
        #expect(settings.panelShortcut?.display == "⌥⌘W" && controller.recordingHint == nil)
        controller.stop()
    }

    @Test("A key that can't be a shortcut shows a hint; the next valid recording clears it")
    func unsupportedKeyHint() {
        let settings = settings()
        let controller = PanelShortcutController(settings: settings, registrar: Registrar()) {}
        controller.beginRecording()
        controller.record(keyCode: 76, flags: [.control, .option], key: "\u{3}") // keypad Enter
        #expect(controller.recordingHint == PanelShortcut.unsupportedKeyHint && controller.isRecording)
        controller.record(keyCode: 114, flags: .control, key: "\u{F746}") // Help
        #expect(controller.recordingHint == PanelShortcut.unsupportedKeyHint && settings.panelShortcut == nil)
        controller.record(keyCode: 9, flags: [.control, .option], key: "v")
        #expect(settings.panelShortcut?.display == "⌃⌥V" && controller.recordingHint == nil)
        controller.stop()
    }

    @Test("Named keys keep their names; only single characters are uppercased")
    func namedKeysShouted() throws {
        let both = UInt32(controlKey | optionKey)
        let space = try #require(PanelShortcut(keyCode: 49, modifiers: both, key: "Space"))
        #expect(space.display == "⌃⌥Space")
        #expect(space.spokenName == "Control Option Space")
        for (code, name) in [(36, "Return"), (48, "Tab"), (53, "Esc"), (117, "⌦"), (51, "Delete")] {
            // Whatever AppKit reported (or an old stored "SPACE"-style value), the name comes from the key code.
            #expect(PanelShortcut(keyCode: UInt32(code), modifiers: both, key: name.uppercased())?.key == name)
        }
        #expect(PanelShortcut(keyCode: 53, modifiers: both, key: "Escape")?.spokenName == "Control Option Escape")
        #expect(PanelShortcut(keyCode: 117, modifiers: both, key: "x")?.spokenName == "Control Option Forward Delete")
        #expect(PanelShortcut.load(["keyCode": 49, "modifiers": controlKey, "key": "SPACE"])?.display == "⌃Space")
        // Letters stay uppercase.
        #expect(PanelShortcut(keyCode: 9, modifiers: both, key: "v")?.display == "⌃⌥V")
    }

    @Test("Function and navigation keys show their names, never AppKit's private-use character")
    func functionKeysShowPrivateUseGlyph() throws {
        let both = UInt32(controlKey | optionKey)
        let expected: [(UInt32, Int, String)] = [
            (122, 0xF704, "F1"), (120, 0xF705, "F2"), (111, 0xF70F, "F12"), (90, 0xF717, "F20"),
            (115, 0xF729, "Home"), (119, 0xF72B, "End"), (116, 0xF72C, "Page Up"), (121, 0xF72D, "Page Down"),
        ]
        for (code, scalar, name) in expected {
            let key = String(UnicodeScalar(UInt32(scalar))!)
            let shortcut = try #require(PanelShortcut(keyCode: code, modifiers: both, key: key))
            #expect(shortcut.display == "⌃⌥" + name)
            #expect(!shortcut.display.unicodeScalars.contains { $0.properties.generalCategory == .privateUse })
        }
        // An unnamed key that only has a private-use character cannot be shown, so it is not accepted.
        #expect(PanelShortcut(keyCode: 114, modifiers: both, key: "\u{F746}") == nil) // Help
    }

    @Test("Named keys record from AppKit's real characters: space, return, tab, escape, delete")
    func namedKeysFromAppKitCharacters() {
        let settings = settings()
        let controller = PanelShortcutController(settings: settings, registrar: Registrar()) {}
        // What `charactersIgnoringModifiers` reports for these keys.
        for (code, key, name) in [(49, " ", "Space"), (36, "\r", "Return"), (48, "\t", "Tab"),
                                  (53, "\u{1b}", "Esc"), (51, "\u{7f}", "Delete"), (117, "\u{F728}", "⌦")] {
            controller.beginRecording()
            #expect(controller.record(keyCode: UInt32(code), flags: [.control, .option], key: key))
            #expect(!controller.isRecording)
            #expect(settings.panelShortcut?.display == "⌃⌥" + name)
        }
        // An unnamed key still needs a character that can be shown.
        #expect(PanelShortcut(keyCode: 9, modifiers: UInt32(controlKey), key: "\u{16}") == nil)
        controller.stop()
    }

    @Test("Escape and Delete alone cancel or clear; with modifiers they are ordinary keys (pinned)")
    func escapeDeleteRouting() {
        let settings = settings()
        let registrar = Registrar()
        let controller = PanelShortcutController(settings: settings, registrar: registrar) {}
        controller.beginRecording()
        controller.record(keyCode: 49, flags: [], key: "Space") // no modifier: ignored, still recording
        #expect(controller.isRecording && settings.panelShortcut == nil)
        controller.record(keyCode: 53, flags: [.control, .option], key: "Escape")
        #expect(!controller.isRecording && settings.panelShortcut?.keyCode == 53)
        controller.stop()
    }

    // MARK: - Popover lifecycle

    @Test("Settings requested while the panel's close never begins does not leave every entry point dead")
    func settingsPendingWithoutClose() {
        // AppDelegate.showSettings calls popover.performClose once. If that close is swallowed
        // (a shown child popup) or refused, settingsCloseFallback decides what happens next.
        var swallowed = PopoverLifecycle()
        swallowed.willOpen()
        _ = swallowed.didShow()
        swallowed.requestSettings()
        // No didClose arrives: the popover is closed directly, which then presents Settings.
        let swallowedFallback = swallowed.settingsCloseFallback(alertHoldsPanel: false)
        #expect(swallowedFallback == .closeDirectly)
        swallowed.didClose(press: 51)
        _ = swallowed.didFinishClose()
        let taken = swallowed.takeSettingsRequest()
        let after = swallowed.plan(for: .primary, panelShown: false, mouse: true, press: 52)
        #expect(taken && after?.openPanel == true)

        // An alert keeps the panel open: the request is dropped and every open path works again.
        var refused = PopoverLifecycle()
        refused.willOpen()
        _ = refused.didShow()
        refused.requestSettings()
        let refusedFallback = refused.settingsCloseFallback(alertHoldsPanel: true)
        #expect(refusedFallback == .dropRequest)
        #expect(!refused.settingsPending)
        let statusClick = refused.plan(for: .primary, panelShown: true, mouse: true, press: 50)
        let hotKey = refused.plan(for: .primary, panelShown: true, mouse: false, press: 50)
        let rightClick = refused.plan(for: .secondary, panelShown: true, mouse: true, press: 50)
        #expect(statusClick?.closePanel == true && hotKey?.closePanel == true && rightClick?.showMenu == true)
        #expect(refused.closesOnOutsideClick(alertHoldsPanel: false, menuTracking: false))
        let notification = refused.notificationOpen()
        #expect(notification == .now)

        // A close that did begin needs no fallback, and the request stays for popoverDidClose.
        var closing = PopoverLifecycle()
        closing.willOpen()
        _ = closing.didShow()
        closing.requestSettings()
        closing.didClose(press: 1)
        let closingFallback = closing.settingsCloseFallback(alertHoldsPanel: false)
        #expect(closingFallback == .none && closing.settingsPending)
        let ignored = closing.notificationOpen()
        #expect(ignored == .ignore)
    }

    @Test("Rapid toggles: many clicks during one close reopen exactly once (pinned)")
    func rapidTogglesDuringClose() {
        var life = PopoverLifecycle()
        life.willOpen()
        _ = life.didShow()
        life.didClose(press: 10)
        for downs in 11...20 {
            let mouse = life.plan(for: .primary, panelShown: false, mouse: true, press: UInt32(downs))
            let key = life.plan(for: .primary, panelShown: false, mouse: false, press: UInt32(downs))
            #expect(mouse == nil && key == nil)
        }
        let reopen = life.didFinishClose()
        let reopenAgain = life.didFinishClose()
        #expect(reopen && !reopenAgain)
        life.willOpen()
        let refresh = life.didShow()
        let refreshAgain = life.didShow()
        #expect(refresh && !refreshAgain)
    }

    @Test("A right click during a close cancels the deferred reopen once the menu hands off (pinned)")
    func rightClickDuringClose() {
        var life = PopoverLifecycle()
        life.willOpen()
        _ = life.didShow()
        life.didClose(press: 1)
        _ = life.plan(for: .primary, panelShown: false, mouse: true, press: 2) // deferred
        let menu = life.plan(for: .secondary, panelShown: false, mouse: true, press: 2)
        #expect(menu == StatusItemClick.Plan(showMenu: true))
        life.invalidate() // AppDelegate's menu handoff
        let reopen = life.didFinishClose()
        #expect(!reopen)
    }

    // MARK: - Forecast popup selection

    @Test("Clicking the open row closes its popup; another row of the account swaps without a close")
    func openRowToggles() {
        var selected: QuotaDetailSelection?
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let key = QuotaKey(provider: "claude", slot: "bughunt", durationMinutes: 300, modelID: nil)
        let weekly = QuotaKey(provider: "claude", slot: "bughunt", durationMinutes: 10_080, modelID: nil)
        QuotaDetailSelection.open(.quota(key), selection: binding)
        #expect(selected == .quota(key))
        QuotaDetailSelection.open(.quota(weekly), selection: binding)
        #expect(selected == .quota(weekly))
        QuotaDetailSelection.open(.quota(weekly), selection: binding)
        #expect(selected == nil)
    }

    @Test("Two non-model windows with an unexpected duration both read Weekly (pinned: Codex parses only 300 and 10080)")
    func tabTitlesForNonStandardDurations() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func entry(_ minutes: Int, _ model: String? = nil, scope: String? = nil) -> QuotaPaceDetailItem {
            let window = UsageWindow(durationMinutes: minutes, usedPercent: 10, resetsAt: now.addingTimeInterval(3600), observedAt: now)
            return QuotaPaceDetailItem(provider: "claude", slot: "claude",
                                       item: UsageWindowItem(id: "\(minutes)\(model ?? "")", label: "x", window: window, retainedAge: nil, modelID: model),
                                       now: now, evidence: .init(), scope: scope)
        }
        let titles = QuotaAccountNavigation([entry(300), entry(10_080), entry(10_080, "a", scope: "Fable"), entry(10_080, "b", scope: "Fable")]).tabs.map(\.title)
        #expect(titles == ["5 hours", "Weekly", "Fable (a)", "Fable (b)"])
    }

    @Test("Missing T3 copy names both supported database files, including the preferred v2 file")
    func missingDatabaseCopy() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let states: [ReadHealth] = [.unavailable(error: "missing"), .stale(lastGood: now, error: "missing")]
        for health in states {
            let headline = PanelHeadline.make(threads: [], health: health, readProblem: .notFound,
                                              hasUsageSource: true, now: now)
            #expect(headline.detail?.contains("statev2.sqlite") == true)
            #expect(headline.detail?.contains("state.sqlite") == true)
        }
    }

    // MARK: - Formatting edge cases

    @Test("A finite but huge used percent formats instead of trapping the panel row")
    func hugePercentCrashes() async {
        // Codex and Claude parsers accept any finite value ≥ 0, and LastUsageCache reloads it.
        await #expect(processExitsWith: .success) {
            _ = UsageFormat.percent(1e19)
        }
        await #expect(processExitsWith: .success) {
            _ = UsageFormat.spokenPercent(1e19)
        }
        #expect(UsageFormat.percent(1e19) == "10000000000000000000%")
        #expect(UsageFormat.spokenPercent(1e19) == "10000000000000000000 percent used")
        #expect(UsageFormat.percent(50) == "50%")
        #expect(UsageFormat.percent(49.5) == "50%")
        #expect(UsageFormat.percent(-0.4) == "0%")
        #expect(UsageFormat.percent(1e6) == "1000000%")
        #expect(UsageFormat.spokenPercent(12.34) == "12.3 percent used")
        #expect(UsageFormat.spokenPercent(7) == "7 percent used")
    }

    @Test("A weekly reset almost 7 days out includes the date instead of today's bare weekday")
    func weeklyResetSameWeekday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 27, hour: 10))! // a Tuesday
        let weekday = { (date: Date) in date.formatted(.dateTime.weekday(.abbreviated).hour().minute()) }
        let dated = { (date: Date) in date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()) }
        // Next week, an hour earlier: same weekday as today.
        let nextWeek = now.addingTimeInterval(7 * 86_400 - 3_600)
        #expect(UsageFormat.reset(nextWeek, used: 40, now: now, calendar: calendar) == "Resets " + dated(nextWeek))
        // Six days and more, even on a different weekday, is dated.
        let sixDays = now.addingTimeInterval(6 * 86_400 + 3_600)
        #expect(UsageFormat.reset(sixDays, used: 40, now: now, calendar: calendar) == "Resets " + dated(sixDays))
        // Tomorrow and later in the week keep the short weekday form.
        let friday = now.addingTimeInterval(3 * 86_400)
        #expect(UsageFormat.reset(friday, used: 40, now: now, calendar: calendar) == "Resets " + weekday(friday))
        // Under 24 h, and the same weekday later today never reach this branch.
        #expect(UsageFormat.reset(now.addingTimeInterval(3_600), used: 40, now: now, calendar: calendar) == "Resets in 1h 0m")
    }

    @Test("Custom hold: stepper and parse edges stay inside 1–1440 (pinned)")
    func customHoldEdges() {
        #expect(HoldMinutes.parse("0015") == 15)
        #expect(HoldMinutes.parse("99999999999999999999999") == nil)
        #expect(HoldMinutes.parse("１５") == nil) // full-width digits
        #expect(HoldMinutes.parse("-5") == nil)
        #expect(HoldMinutes.stepped("1440", up: true) == 1440)
        #expect(HoldMinutes.stepped("1", up: false) == 1)
        #expect(HoldMinutes.stepped("abc", up: true) == 15)
        #expect(HoldMinutes.stepped("15", up: false) == 1)
        #expect(AwakeLine.left(Date(timeIntervalSince1970: 100.001), Date(timeIntervalSince1970: 100)) == "1m left")
        #expect(AwakeLine.left(Date(timeIntervalSince1970: 100), Date(timeIntervalSince1970: 100)) == "ending")
    }
}
