import Foundation
import Testing
@testable import Vigil

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func win(_ percent: Double, minutes: Int = 300) -> UsageWindow {
    UsageWindow(durationMinutes: minutes, usedPercent: percent, resetsAt: nil, observedAt: now.addingTimeInterval(-60))
}

private func claude(fiveHour: Double? = nil, weekly: Double? = nil, nickname: String? = nil) -> MenuBarAccountInput {
    var windows: [MenuBarWindowInput] = []
    if let fiveHour { windows.append(MenuBarWindowInput(kind: .fiveHour, window: win(fiveHour))) }
    if let weekly { windows.append(MenuBarWindowInput(kind: .weekly, window: win(weekly, minutes: 10_080))) }
    return MenuBarAccountInput(account: .claude, nickname: nickname, age: 60, receivedAt: now.addingTimeInterval(-60), windows: windows)
}

private func resolve(
    claude: MenuBarAccountInput, limits: MenuBarLimit.Selection, mode: MenuBarMode = .usage, show: MenuBarShowUsage = .always
) -> MenuBarPresentation {
    MenuBarReadoutFormatter.resolve(MenuBarInput(
        aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
        codex: MenuBarAccountInput(account: .codex, availability: .notSetUp),
        codex2: MenuBarAccountInput(account: .codex2, availability: .notSetUp), claude: claude,
        preferences: MenuBarPreferences(mode: mode, limits: limits, showUsage: show), now: now))
}

@Suite("Menu bar bug hunt")
struct MenuBarBugHuntTests {
    @Test("Tooltip names a hidden window once even when Highest used and a tick both hide it")
    func hiddenOnce() {
        let p = resolve(claude: claude(fiveHour: 10, weekly: 20),
                        limits: [MenuBarLimit(.claude, .window(.weekly)): nil, MenuBarLimit(.claude, .highest): nil], show: .atLeast75)
        #expect(p.tooltip.components(separatedBy: "weekly hidden below 75%").count == 2, Comment(rawValue: p.tooltip))
        #expect(p.tooltip.hasSuffix("\nClaude · highest: weekly hidden below 75% (now 20%)"), Comment(rawValue: p.tooltip))
    }

    @Test("Tooltip percent never rounds a fraction up to a misleading .0")
    func fractionalRounding() {
        let p = resolve(claude: claude(fiveHour: 99.96, weekly: 0.04), limits: [MenuBarLimit(.claude, .highest): nil])
        #expect(!p.tooltip.contains(".0%"), Comment(rawValue: p.tooltip))
    }

    @Test("Sanitize leaves no trailing space when the clip lands on a space")
    func sanitizeTrim() {
        let text = MenuBarText.sanitize(String(repeating: "a", count: 39) + " b")
        #expect(text == String(repeating: "a", count: 39))
    }

    @Test("Status mode with every selected account off does not claim usage is switched off")
    func statusModeAllOff() {
        let p = resolve(claude: MenuBarAccountInput(account: .claude, availability: .notSetUp),
                        limits: MenuBarLimit.defaultSelection, mode: .status)
        #expect(!p.tooltip.contains("Menu bar usage off"))
    }
}
