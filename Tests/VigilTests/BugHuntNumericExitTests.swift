import Foundation
import Testing
@testable import Vigil

@Suite("Bug hunt: numeric crash isolation")
struct BugHuntNumericExitTests {
    @Test("An out-of-range provider duration must throw rather than terminate Vigil")
    func oversizedDurationDoesNotTrap() async {
        await #expect(processExitsWith: .success) {
            let data = Data(#"{"rateLimits":{"primary":{"windowDurationMins":1e100,"usedPercent":12}}}"#.utf8)
            // A parser error is fine; a process trap is not.
            _ = try? CodexUsageParser.snapshot(from: data)
        }
    }

    @Test("An oversized finite usage value must not crash tooltip formatting")
    func oversizedPercentDoesNotTrap() async {
        await #expect(processExitsWith: .success) {
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            // The parser now rejects it; build the window directly so formatting is still exercised.
            let data = Data(#"{"rateLimits":{"primary":{"windowDurationMins":300,"usedPercent":1e100}}}"#.utf8)
            if (try? CodexUsageParser.snapshot(from: data, receivedAt: date)) != nil { exit(1) }
            for used in [1e100, -1e100, 1_000, 999.6] {
                let window = UsageWindow(durationMinutes: 300, usedPercent: used, resetsAt: nil, observedAt: date)
                let input = MenuBarInput(
                    aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
                    codex: MenuBarAccountInput(account: .codex, receivedAt: date,
                                              windows: [.init(kind: .fiveHour, window: window)]),
                    codex2: .init(account: .codex2, availability: .notSetUp),
                    claude: .init(account: .claude, availability: .notSetUp),
                    preferences: MenuBarPreferences(limits: [MenuBarLimit(.codex, .highest): nil]), now: date
                )
                _ = MenuBarReadoutFormatter.resolve(input)
                _ = MenuBarText.percent(used)
            }
        }
    }
}
