import Foundation
import Testing
@testable import Vigil

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func window(_ percent: Double, age: TimeInterval = 60, reset: Date? = nil, minutes: Int = 300) -> UsageWindow {
    UsageWindow(durationMinutes: minutes, usedPercent: percent, resetsAt: reset, observedAt: now.addingTimeInterval(-age))
}

/// A healthy account whose reading arrived `age` seconds ago.
private func account(
    _ ref: AccountRef, fiveHour: Double? = nil, weekly: Double? = nil, models: [(String, String, Double)] = [],
    age: TimeInterval = 60, nickname: String? = nil, availability: UsageAvailability = .present,
    hasReading: Bool = true, failure: String? = nil, paused: Bool = false, previous: Bool = false,
    stale: Bool = false, reset: Date? = nil
) -> MenuBarAccountInput {
    var windows: [MenuBarWindowInput] = []
    if let fiveHour { windows.append(MenuBarWindowInput(kind: .fiveHour, window: window(fiveHour, age: age, reset: reset))) }
    if let weekly { windows.append(MenuBarWindowInput(kind: .weekly, window: window(weekly, age: age, reset: reset, minutes: 10_080))) }
    for (id, name, percent) in models {
        windows.append(MenuBarWindowInput(kind: .model(id), name: name, window: window(percent, age: age, minutes: 10_080)))
    }
    return MenuBarAccountInput(
        account: ref, nickname: nickname, availability: availability, failure: failure, isPaused: paused,
        previousAccount: previous, accountStale: stale || failure != nil || previous,
        age: hasReading ? age : nil, receivedAt: hasReading ? now.addingTimeInterval(-age) : nil, windows: windows
    )
}

private func notSetUp(_ ref: AccountRef) -> MenuBarAccountInput {
    MenuBarAccountInput(account: ref, availability: .notSetUp)
}

private func input(
    codex: MenuBarAccountInput = notSetUp(.codex), codex2: MenuBarAccountInput = notSetUp(.codex2),
    claude: MenuBarAccountInput = notSetUp(.claude), items: [String] = ["codexFiveHour", "codex2FiveHour", "claudeFiveHour"],
    mode: MenuBarMode = .both, show: MenuBarShowUsage = .always, labels: MenuBarLabelStyle = .marksAndTags,
    waitingCount: MenuBarWaitingCount = .whenTwoOrMore, aggregate: AggregateState = .working,
    counts: AttentionCounts = AttentionCounts(working: 1, waiting: 0, unknown: 0), health: MenuBarThreadHealth = .healthy
) -> MenuBarInput {
    MenuBarInput(
        aggregate: aggregate, counts: counts, health: health, awake: .keeping,
        codex: codex, codex2: codex2, claude: claude,
        preferences: MenuBarPreferences(mode: mode, limits: MenuBarLimit.migrate(items), showUsage: show, labels: labels, waitingCount: waitingCount),
        now: now
    )
}

/// Pre-B43 item names, migrated like a saved selection: "tightest" ticks all three Highest used.
private let legacyAll = ["codexFiveHour", "codexWeekly", "codex2FiveHour", "codex2Weekly",
                         "claudeFiveHour", "claudeWeekly", "claudeOpusWeekly", "tightest"]

private func resolve(_ input: MenuBarInput) -> MenuBarPresentation { MenuBarReadoutFormatter.resolve(input) }

@Suite("Menu bar readout")
struct MenuBarReadoutTests {
    @Test("Full limits hide until reset, and highest chooses a remaining window")
    func hideFullLimits() {
        var value = input(codex: account(.codex, fiveHour: 100, weekly: 80, reset: now.addingTimeInterval(60)),
                          items: ["codexFiveHour"], mode: .usage)
        #expect(resolve(value).slots.count == 1)
        value.preferences.hideFullLimits = true
        #expect(resolve(value).slots.isEmpty && resolve(value).showsStatus)
        value.now = now.addingTimeInterval(60)
        #expect(resolve(value).slots.count == 1)
        value.now = now
        value.preferences.limits = [MenuBarLimit(.codex, .highest): nil]
        #expect(resolve(value).slots.first?.percent == 80)
        value.codex.windows[0].window = window(99, reset: now.addingTimeInterval(60))
        #expect(resolve(value).slots.first?.percent == 99)
        value.codex.windows[0].window = window(100)
        #expect(resolve(value).slots.first?.percent == 100)
    }

    // MARK: Glyph and count

    @Test("Four glyphs; waiting badge only when healthy waiting, 2+ and enabled")
    func glyphAndCount() {
        let symbols = [AggregateState.waiting, .working, .unknown, .idle].map { resolve(input(mode: .status, aggregate: $0)).symbolName }
        #expect(symbols == ["exclamationmark.circle.fill", "bolt.fill", "questionmark.circle", "flame"])
        func count(_ waiting: Int, aggregate: AggregateState = .waiting, setting: MenuBarWaitingCount = .whenTwoOrMore,
                   mode: MenuBarMode = .both) -> String? {
            resolve(input(mode: mode, waitingCount: setting, aggregate: aggregate,
                          counts: AttentionCounts(working: 0, waiting: waiting, unknown: 0))).count
        }
        #expect(count(0) == nil && count(1) == nil)
        #expect(count(2) == "2" && count(9) == "9" && count(10) == "10" && count(99) == "99")
        #expect(count(100) == "99+" && count(250) == "99+")
        #expect(count(5, setting: .off) == nil)
        #expect(count(5, mode: .status) == "5")
        // Unhealthy tracking makes the aggregate unknown: retained waiting rows are not current counts.
        #expect(count(5, aggregate: .unknown) == nil)
        let exact = resolve(input(aggregate: .waiting, counts: AttentionCounts(working: 0, waiting: 250, unknown: 0)))
        #expect(exact.tooltip.contains("250 waiting"))
    }

    @Test("The short tooltip leaves banked resets to the panel, known or not (2026-11-05)")
    func bankedResetTooltip() {
        func tooltip(_ resets: BankedResets?) -> String {
            var codex = account(.codex, fiveHour: 10)
            codex.bankedResets = resets
            return resolve(input(codex: codex)).tooltip
        }
        for resets in [BankedResets(count: 2), BankedResets(count: 0), nil] {
            #expect(tooltip(resets) == "Vigil · 1 working · keeping awake\nCodex 1 · 5h 10%")
        }
    }

    @Test("Unhealthy read resolves unknown despite retained waiting; snoozed waiting is excluded")
    func aggregatePrecedence() {
        func summary(_ state: ThreadState, muted: Bool = false) -> ThreadSummary {
            ThreadSummary(threadId: UUID().uuidString, title: "t", projectId: nil, projectTitle: nil, updatedAt: nil,
                          snoozedUntil: nil, isMuted: muted, pendingApprovalCount: 0, pendingUserInputCount: 0,
                          hasActionableProposedPlan: false, hasRunning: false, runningSince: nil,
                          hasUnknownTurnState: false, state: state, observedStateSince: now)
        }
        let waiting = [summary(.waiting), summary(.waiting)]
        #expect(StateDeriver.computeAggregate(summaries: waiting, health: .stale(lastGood: now, error: "x")) == .unknown)
        let snoozed = [summary(.waiting, muted: true), summary(.waiting, muted: true), summary(.working)]
        #expect(StateDeriver.computeAggregate(summaries: snoozed, health: .ok(at: now)) == .working)
        #expect(AttentionCounts(snoozed).waiting == 0)
        let lost = resolve(input(aggregate: .unknown, health: .lost(lastGood: now.addingTimeInterval(-180))))
        #expect(lost.tooltip.hasPrefix("Vigil · T3 tracking lost; last good read 3m ago · keeping awake\n"))
        #expect(!lost.tooltip.contains("All quiet"))
        // Both shows the "?" beside the limits, as Agent status does.
        let lostBoth = resolve(input(codex: account(.codex, fiveHour: 20), items: ["codexFiveHour"], mode: .both,
                                     aggregate: .unknown, health: .lost(lastGood: nil)))
        #expect(lostBoth.showsStatus && lostBoth.statusIsLive && !lostBoth.slots.isEmpty)
        #expect(lostBoth.symbolName == AggregateState.unknown.systemSymbolName)
        #expect(MenuBarHelpDescription.lines(lostBoth).first?.text == "Agent status: Vigil can’t tell what your agents are doing.")
        #expect(resolve(input(aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0)))
            .tooltip.hasPrefix("Vigil · All quiet · keeping awake\n"))
    }

    // MARK: Thresholds

    @Test("Thresholds compare the raw percent: below hidden, equal and above visible")
    func thresholds() {
        for (show, threshold) in [(MenuBarShowUsage.atLeast50, 50.0), (.atLeast75, 75), (.atLeast90, 90)] {
            for (value, visible) in [(threshold - 0.1, false), (threshold, true), (threshold + 5, true)] {
                let result = resolve(input(codex: account(.codex, fiveHour: value), items: ["codexFiveHour"], show: show))
                #expect(result.slots.isEmpty == !visible, "\(show) \(value)")
            }
        }
        let rounded = resolve(input(codex: account(.codex, fiveHour: 74.9), items: ["codexFiveHour"], show: .atLeast75))
        #expect(rounded.slots.isEmpty)
        // The exact value, so 74.9 never reads as the 75 it is hidden below.
        #expect(rounded.tooltip.contains("Codex 1 · 5h hidden below 75% (now 74.9%)"), Comment(rawValue: rounded.tooltip))
        let zero = resolve(input(codex: account(.codex, fiveHour: 0), items: ["codexFiveHour"], show: .always))
        #expect(zero.slots.map(\.valueText) == ["0%"])
    }

    @Test("Status only suppresses usage completely, even failures, while the tooltip explains")
    func statusOnly() {
        let failing = account(.codex, hasReading: false, failure: "Probe timed out")
        let result = resolve(input(codex: failing, items: ["codexFiveHour", "tightest"], mode: .status))
        #expect(result.slots.isEmpty)
        #expect(result.tooltip == """
            Vigil · 1 working · keeping awake
            Menu bar usage off (Status) · click for limits
            Codex 1 · unavailable · Probe timed out
            """)
    }

    // MARK: Error conditions

    @Test("Retained failure keeps its old percent, degraded, with age and failure in the tooltip")
    func retainedFailure() {
        let codex = account(.codex, fiveHour: 82, age: 18 * 60, failure: "Probe timed out")
        let result = resolve(input(codex: codex, items: ["codexFiveHour"], show: .atLeast90))
        #expect(result.slots.count == 1)
        #expect(result.slots[0].valueText == "82%" && result.slots[0].degraded)
        #expect(result.tooltip.contains("Codex 1 · 5h last known 82% · 18m ago · Probe timed out"), Comment(rawValue: result.tooltip))
    }

    @Test("Failure without data is a dash, never 0%")
    func failureDash() {
        let codex = account(.codex, hasReading: false, failure: "Login required")
        let result = resolve(input(codex: codex, items: ["codexFiveHour"], show: .atLeast75))
        #expect(result.slots.map { $0.valueText } == ["!"])
        #expect(result.slots[0].degraded && result.slots[0].percent == nil)
    }

    @Test("Only when stale or failing: stale included, healthy refreshing excluded, paused and previous degraded")
    func staleOrFailing() {
        func shown(_ codex: MenuBarAccountInput) -> Bool {
            !resolve(input(codex: codex, items: ["codexWeekly"], show: .staleOrFailing)).slots.isEmpty
        }
        #expect(shown(account(.codex, weekly: 10, stale: true)))
        var refreshing = account(.codex, weekly: 99)
        refreshing.isRefreshing = true
        #expect(!shown(refreshing))
        #expect(shown(account(.codex, weekly: 10, previous: true)))
        let paused = resolve(input(claude: account(.claude, weekly: 10, paused: true), items: ["claudeWeekly"], show: .staleOrFailing))
        #expect(paused.slots.first?.degraded == true)
        #expect(paused.tooltip.contains("paused after unexpected activity"))
    }

    @Test("Checking and first reading show ellipsis under every condition")
    func startupStates() {
        let checking = MenuBarAccountInput(account: .codex, availability: .checking)
        let reading = MenuBarAccountInput(account: .codex, availability: .present, isRefreshing: true)
        for show in MenuBarShowUsage.allCases {
            for codex in [checking, reading] {
                #expect(resolve(input(codex: codex, items: ["codexFiveHour", "tightest"], show: show)).slots.map(\.valueText) == ["…"])
            }
        }
        let reading2 = MenuBarAccountInput(account: .codex2, availability: .present, isRefreshing: true)
        let tooltip = resolve(input(codex: checking, codex2: reading2, items: ["codexFiveHour", "codex2Weekly"])).tooltip
        #expect(tooltip == "Vigil · 1 working · keeping awake\nCodex 1 · 5h reading\nCodex 2 · weekly reading")
    }

    // MARK: Retention

    @Test("An old retained weekly does not stale a fresh five-hour sibling")
    func retainedSibling() {
        var codex = account(.codex, fiveHour: 80, age: 30)
        codex.windows.append(MenuBarWindowInput(kind: .weekly, window: window(40, age: 3_000, minutes: 10_080)))
        let result = resolve(input(codex: codex, items: ["codexFiveHour", "codexWeekly"], show: .always))
        #expect(result.slots.map(\.degraded) == [false, true])
        #expect(result.slots.map(\.valueText) == ["80%", "40%"])
        // Combined coverage still records the stale candidate.
        let combined = resolve(input(codex: codex, items: ["tightest"], show: .always))
        #expect(combined.slots.first?.degraded == true)
        #expect(combined.tooltip.contains("Codex 1 · highest: 5h 80% · coverage incomplete: weekly retained"), Comment(rawValue: combined.tooltip))
    }

    // MARK: Tightest

    @Test("Highest used picks one window for each Codex account")
    func tightestCodex() {
        let result = resolve(input(codex: account(.codex, fiveHour: 40, weekly: 70), codex2: account(.codex2, weekly: 81),
                                   items: ["tightest"]))
        #expect(result.slots.count == 2)
        #expect(result.slots[1].identity == .window(.codex2, .weekly))
        #expect(result.slots[1].tag == "2" && result.slots[1].valueText == "81%")
        #expect(!result.slots[0].degraded)
        #expect(!result.tooltip.contains("coverage incomplete"))
    }

    @Test("A Claude model wins without a compact bar suffix")
    func tightestClaudeModel() {
        let claude = account(.claude, fiveHour: 20, weekly: 30, models: [("sonnet", "Sonnet", 95)])
        let slot = resolve(input(claude: claude, items: ["tightest"])).slots[0]
        #expect(slot.identity == .window(.claude, .model("sonnet")))
        #expect(slot.modelName == nil && slot.tag == nil)
        #expect(slot.windowField == .compact)
    }

    @Test("Ties are stable within each account under reordered input")
    func ties() {
        let a = resolve(input(codex: account(.codex, fiveHour: 50, weekly: 50), codex2: account(.codex2, fiveHour: 50),
                              items: ["tightest"]))
        #expect(a.slots[0].identity == .window(.codex, .fiveHour))
        var reordered = account(.codex, fiveHour: 50, weekly: 50)
        reordered.windows.reverse()
        let b = resolve(input(codex: reordered, codex2: account(.codex2, fiveHour: 50), items: ["tightest"]))
        #expect(b.slots[0].identity == .window(.codex, .fiveHour))
        // Fresh beats a stale account on an equal value.
        let fresh = resolve(input(codex: account(.codex, fiveHour: 60, stale: true), codex2: account(.codex2, weekly: 60),
                                  items: ["tightest"]))
        #expect(fresh.slots.map(\.identity) == [.window(.codex, .fiveHour), .window(.codex2, .weekly)])
        let models = account(.claude, models: [("sonnet", "Sonnet", 70), ("opus", "Opus", 70)])
        #expect(resolve(input(claude: models, items: ["tightest"])).slots[0].identity == .window(.claude, .model("opus")))
    }

    @Test("No summing: the maximum is one window's value")
    func noSumming() {
        let result = resolve(input(codex: account(.codex, fiveHour: 40), codex2: account(.codex2, fiveHour: 45),
                                   items: ["tightest"]))
        #expect(result.slots.map(\.valueText) == ["40%", "45%"])
    }

    @Test("A stale higher reading is the qualified highest reported")
    func staleHigher() {
        let result = resolve(input(codex: account(.codex, fiveHour: 90, stale: true), codex2: account(.codex2, weekly: 50),
                                   items: ["tightest"], show: .atLeast75))
        #expect(result.slots[0].identity == .window(.codex, .fiveHour))
        #expect(result.slots[0].degraded)
        #expect(result.tooltip == """
            Vigil · 1 working · keeping awake
            Codex 1 · highest: 5h last known 90% · 1m ago · stale
            Codex 2 · highest: weekly hidden below 75% (now 50%)
            """)
    }

    @Test("A failed account does not degrade or reveal a healthy peer below threshold")
    func failedPeer() {
        let result = resolve(input(codex: account(.codex, hasReading: false, failure: "Probe timed out"),
                                   codex2: account(.codex2, weekly: 30), items: ["tightest"], show: .atLeast75))
        #expect(result.slots.map(\.valueText) == ["!"])
        #expect(result.tooltip.contains("\nCodex 1 · unavailable · Probe timed out\n"))
        #expect(result.tooltip.hasSuffix("\nCodex 2 · highest: weekly hidden below 75% (now 30%)"))
    }

    @Test("No numeric candidates: account failure marker, startup ellipsis, absent accounts omitted")
    func tightestEmpty() {
        let failed = resolve(input(codex: account(.codex, hasReading: false, failure: "Login required"),
                                   items: ["tightest"], show: .atLeast90))
        #expect(failed.slots.count == 1)
        #expect(failed.slots[0].identity == .window(.codex, .fiveHour))
        #expect(failed.slots[0].tag == "1" && failed.slots[0].valueText == "!")
        #expect(resolve(input(items: ["tightest"])).slots.isEmpty)
        let starting = resolve(input(codex: MenuBarAccountInput(account: .codex, availability: .checking),
                                     codex2: MenuBarAccountInput(account: .codex2), items: ["tightest"]))
        #expect(starting.slots.map(\.valueText) == ["…", "…"])
        let noWindows = resolve(input(claude: account(.claude), items: ["tightest"]))
        #expect(noWindows.slots.isEmpty)
        #expect(noWindows.tooltip.hasSuffix("\nNo limits in the menu bar · click for limits\nClaude · no usage reported"))
    }

    // MARK: Selection

    @Test("Explicit items resolve their own window; Highest used expands per account")
    func allNine() {
        let codex = account(.codex, fiveHour: 11, weekly: 12)
        let codex2 = account(.codex2, fiveHour: 21, weekly: 22)
        let claude = account(.claude, fiveHour: 31, weekly: 32, models: [("opus", "Opus", 33)])
        let expected: [String: (MenuBarSlot.Identity, String)] = [
            "codexFiveHour": (.window(.codex, .fiveHour), "11%"),
            "codexWeekly": (.window(.codex, .weekly), "12%"),
            "codex2FiveHour": (.window(.codex2, .fiveHour), "21%"),
            "codex2Weekly": (.window(.codex2, .weekly), "22%"),
            "claudeFiveHour": (.window(.claude, .fiveHour), "31%"),
            "claudeWeekly": (.window(.claude, .weekly), "32%"),
            "claudeOpusWeekly": (.window(.claude, .model("opus")), "33%"),
            "tightest": (.window(.claude, .model("opus")), "33%"),
        ]
        for item in legacyAll {
            let slots = resolve(input(codex: codex, codex2: codex2, claude: claude, items: [item])).slots
            #expect(slots.count == (item == "tightest" ? 3 : 1))
            let checked = item == "tightest" ? slots.last : slots.first
            #expect(checked?.identity == expected[item]?.0 && checked?.valueText == expected[item]?.1, "\(item)")
            #expect(slots.allSatisfy { $0.selections.count == 1 })
        }
        let all = resolve(input(codex: codex, codex2: codex2, claude: claude, items: legacyAll))
        #expect(all.slots.count == 7)
        #expect(all.tooltip.split(separator: "\n").count == 1 + 7, "header, then one line per drawn slot")
    }

    @Test("An unavailable pinned window never substitutes; missing is not 0% or failure")
    func pinnedMissing() {
        let codex2 = account(.codex2, weekly: 90)
        let result = resolve(input(codex2: codex2, items: ["codex2FiveHour"], show: .always))
        #expect(result.slots.isEmpty)
        #expect(result.tooltip.hasSuffix("\nCodex 2 · 5h not reported (weekly not substituted)"))
    }

    @Test("Exact opus id: absent then appears; other models never substitute")
    func opusExact() {
        let sonnet = account(.claude, models: [("sonnet", "Sonnet", 99), ("opus 4", "Opus 4", 98)])
        let absent = resolve(input(claude: sonnet, items: ["claudeOpusWeekly"]))
        #expect(absent.slots.isEmpty)
        #expect(absent.tooltip.hasSuffix("\nClaude · Opus weekly not reported"), Comment(rawValue: absent.tooltip))
        let present = account(.claude, models: [("sonnet", "Sonnet", 99), ("opus", "Opus", 40)])
        let slot = resolve(input(claude: present, items: ["claudeOpusWeekly"])).slots[0]
        #expect(slot.valueText == "40%" && slot.modelName == nil && slot.limitLabel == "Opus")
    }

    @Test("Explicit plus automatic on the same winner deduplicates, unioning degradation and width")
    func dedup() {
        let codex2 = account(.codex2, fiveHour: 81)
        let codex = account(.codex, weekly: 20, stale: true)
        let result = resolve(input(codex: codex, codex2: codex2, items: ["codex2FiveHour", "tightest"]))
        #expect(result.slots.count == 2)
        #expect(result.slots[1].selections == [MenuBarLimit(.codex2, .window(.fiveHour)), MenuBarLimit(.codex2, .highest)])
        #expect(!result.slots[1].degraded)
        #expect(result.tooltip.hasSuffix("\nCodex 1 · highest: weekly last known 20% · 1m ago · stale\nCodex 2 · highest: 5h 81%"))
        let claude = account(.claude, models: [("opus", "Opus", 90)])
        let merged = resolve(input(claude: claude, items: ["claudeOpusWeekly", "tightest"])).slots
        #expect(merged.count == 1 && merged[0].windowField == .model)
        let different = resolve(input(codex: account(.codex, fiveHour: 10, weekly: 90), items: ["codexFiveHour", "tightest"]))
        #expect(different.slots.map(\.identity) == [.window(.codex, .fiveHour), .window(.codex, .weekly)])
    }

    @Test("An empty selection yields only state and count")
    func emptySelection() {
        let result = resolve(input(codex: account(.codex, fiveHour: 99), items: [], aggregate: .waiting,
                                   counts: AttentionCounts(working: 0, waiting: 3, unknown: 0)))
        #expect(result.slots.isEmpty && result.count == "3")
        #expect(result.symbolName == "exclamationmark.circle.fill")
    }

    // MARK: Labels and privacy

    @Test("Marks use fixed tags 1 and 2; Claude has no digit; Plain text uses raw ids")
    func labels() {
        let codex = account(.codex, fiveHour: 80), codex2 = account(.codex2, fiveHour: 85)
        let claude = account(.claude, weekly: 90)
        let marks = resolve(input(codex: codex, codex2: codex2, claude: claude,
                                  items: ["codexFiveHour", "codex2FiveHour", "claudeWeekly"]))
        #expect(marks.slots.map(\.tag) == ["1", "2", nil])
        #expect(marks.labels == .marksAndTags)
        let plain = resolve(input(codex: codex, codex2: codex2, claude: claude,
                                  items: ["codexFiveHour", "codex2FiveHour", "claudeWeekly"], labels: .plainText))
        #expect(plain.slots.map(\.accountText) == ["Codex", "Codex 2", "Claude"])
        #expect(plain.labels == .plainText)
        // Tags never renumber when only codex2 is set up.
        let only2 = resolve(input(codex2: codex2, items: ["tightest"]))
        #expect(only2.slots[0].tag == "2")
    }

    @Test("Claude 2: omitted while not set up; ordered last, tagged 2, named in the tooltip; Highest used stays per account")
    func claude2Readout() {
        let claude = account(.claude, fiveHour: 40, weekly: 95)
        let claude2 = account(.claude2, fiveHour: 70, weekly: 20, models: [("opus", "Opus", 88)], nickname: "Home")
        let limits: MenuBarLimit.Selection = [
            MenuBarLimit(.claude2, .window(.fiveHour)): nil, MenuBarLimit(.claude, .window(.fiveHour)): nil,
            MenuBarLimit(.codex, .window(.fiveHour)): nil, MenuBarLimit(.claude2, .highest): nil, MenuBarLimit(.claude, .highest): nil,
        ]
        func make(_ second: MenuBarAccountInput?, labels: MenuBarLabelStyle = .marksAndTags) -> MenuBarInput {
            MenuBarInput(
                aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
                codex: account(.codex, fiveHour: 10), codex2: notSetUp(.codex2), claude: claude, claude2: second,
                preferences: MenuBarPreferences(mode: .usage, limits: limits, labels: labels), now: now
            )
        }
        let on = resolve(make(claude2))
        #expect(on.slots.map(\.identity) == [
            .window(.codex, .fiveHour), .window(.claude, .fiveHour), .window(.claude, .weekly),
            .window(.claude2, .fiveHour), .window(.claude2, .model("opus")),
        ])
        #expect(on.slots.map(\.tag) == ["1", nil, nil, "2", "2"])
        #expect(on.slots.map(\.valueText) == ["10%", "40%", "95%", "70%", "88%"])
        #expect(on.slots.allSatisfy { $0.provider == ($0.tag == "1" ? .codex : .claude) })
        #expect(on.tooltip == """
            Vigil · All quiet
            Codex 1 · 5h 10%
            Claude · 5h 40%
            Claude · highest: weekly 95%
            Claude · Home · 5h 70%
            Claude · Home · highest: Opus weekly 88%
            """)
        let plain = resolve(make(claude2, labels: .plainText))
        #expect(plain.slots.map(\.accountText) == ["Codex", "Claude", "Claude", "Claude 2", "Claude 2"])

        // Off: the default input and an explicit not-set-up account resolve identically.
        let off = resolve(make(nil))
        #expect(off == resolve(make(notSetUp(.claude2))))
        #expect(off.slots.map(\.identity) == [.window(.codex, .fiveHour), .window(.claude, .fiveHour), .window(.claude, .weekly)])
        #expect(!off.tooltip.contains("Claude 2"))

        // Ties: equal percent prefers the earlier account in the stable order.
        let tie = resolve(MenuBarInput(
            aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
            codex: notSetUp(.codex), codex2: notSetUp(.codex2),
            claude: account(.claude, fiveHour: 50), claude2: account(.claude2, fiveHour: 50),
            preferences: MenuBarPreferences(mode: .usage, limits: [MenuBarLimit(.claude2, .window(.fiveHour)): nil, MenuBarLimit(.claude, .window(.fiveHour)): nil]),
            now: now
        ))
        #expect(tie.slots.map(\.identity) == [.window(.claude, .fiveHour), .window(.claude2, .fiveHour)])
        #expect(MenuBarLimit(.claude, .highest) < MenuBarLimit(.claude2, .window(.fiveHour)))
    }

    @Test("Badges replace the tag only: text, symbol and none; tooltip names are unchanged")
    func badges() {
        let codex = account(.codex, fiveHour: 80), codex2 = account(.codex2, fiveHour: 85)
        let claude = account(.claude, weekly: 90), claude2 = account(.claude2, fiveHour: 10)
        let limits: MenuBarLimit.Selection = [
            MenuBarLimit(.codex, .window(.fiveHour)): nil, MenuBarLimit(.codex2, .window(.fiveHour)): nil,
            MenuBarLimit(.claude, .window(.weekly)): nil, MenuBarLimit(.claude2, .window(.fiveHour)): nil,
        ]
        func make(_ badges: [AccountRef: MenuBarAccountBadge]) -> MenuBarPresentation {
            resolve(MenuBarInput(
                aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
                codex: codex, codex2: codex2, claude: claude, claude2: claude2,
                preferences: MenuBarPreferences(mode: .usage, limits: limits, badges: badges), now: now))
        }
        let standard = make([:])
        #expect(standard.slots.map(\.tag) == ["1", "2", nil, "2"])
        #expect(standard.slots.allSatisfy { $0.tagSymbol == nil })
        let custom = make([.codex: .text("W"), .codex2: .none, .claude: .symbol("star.fill"), .claude2: .text("H")])
        #expect(custom.slots.map(\.tag) == ["W", nil, nil, "H"])
        #expect(custom.slots.map(\.tagSymbol) == [nil, nil, "star.fill", nil])
        #expect(custom.tooltip == standard.tooltip && custom.accessibilityValue == standard.accessibilityValue)
    }

    @Test("Nicknames appear only in the tooltip, emoji intact")
    func nicknames() {
        let nickname = "🧑‍💻 Work"
        let codex2 = account(.codex2, fiveHour: 85, nickname: nickname)
        let result = resolve(input(codex2: codex2, items: ["codex2FiveHour"]))
        #expect(result.tooltip.contains("Codex · 🧑‍💻 Work"))
        let slot = result.slots[0]
        for text in [slot.accountText, slot.valueText, slot.tag ?? "", slot.modelName ?? ""] {
            #expect(!text.contains("Work"))
        }
    }

    @Test("Malicious model names are sanitized inline and in the tooltip")
    func sanitizedModel() {
        let claude = account(.claude, models: [("evil", "Evil\nName\u{0007}\tX", 95)])
        let result = resolve(input(claude: claude, items: ["tightest"]))
        #expect(result.slots[0].modelName == nil && result.tooltip.contains("Evil Name X"))
        #expect(!result.tooltip.contains("\u{0007}"))
        #expect(result.tooltip.split(separator: "\n").allSatisfy { !$0.contains("\t") })
        #expect(result.tooltip == "Vigil · 1 working · keeping awake\nClaude · highest: Evil Name X weekly 95%")
    }

    @Test("The tooltip has one line per menu bar item, left to right")
    func tooltipNamesItems() {
        let codex = account(.codex, fiveHour: 10, weekly: 70)
        let result = resolve(input(codex: codex, items: ["codexFiveHour", "codexWeekly"]))
        #expect(result.tooltip.split(separator: "\n").dropFirst() == ["Codex 1 · 5h 10%", "Codex 1 · weekly 70%"])
        // A Highest used placeholder stands for the whole account: no 5h is claimed.
        let highestOnly = resolve(input(codex: account(.codex, hasReading: false), items: ["tightest"]))
        #expect(highestOnly.tooltip.split(separator: "\n").dropFirst() == ["Codex 1 · reading"], Comment(rawValue: highestOnly.tooltip))
        let failed = resolve(input(codex: account(.codex, hasReading: false, failure: "Login required"), items: ["tightest"]))
        #expect(failed.tooltip.split(separator: "\n").dropFirst() == ["Codex 1 · unavailable · Login required"])
    }

    // MARK: Numeric and reset edges

    @Test("Numeric display boundaries and bounded overflow")
    func numericEdges() {
        let cases: [(Double, String)] = [(0, "0%"), (9, "9%"), (10, "10%"), (99, "99%"), (100, "100%"),
                                         (101, "101%"), (999, "999%"), (999.4, "999%"), (1000, "999+%")]
        for (value, text) in cases {
            let slot = resolve(input(codex: account(.codex, fiveHour: value), items: ["codexFiveHour"])).slots[0]
            #expect(slot.valueText == text, "\(value)")
        }
        let overflow = resolve(input(codex: account(.codex, fiveHour: 1234), items: ["codexFiveHour"]))
        // The tooltip gives the whole value the bar clips.
        #expect(overflow.tooltip.hasSuffix("\nCodex 1 · 5h 1234%"))
    }

    @Test("Non-finite or negative values fail closed without winning")
    func invalidNumbers() {
        for bad in [Double.nan, .infinity, -5] {
            let explicit = resolve(input(codex: account(.codex, fiveHour: bad), items: ["codexFiveHour"], show: .atLeast75))
            #expect(explicit.slots.map(\.valueText) == ["!"])
            let combined = resolve(input(codex: account(.codex, fiveHour: bad), codex2: account(.codex2, weekly: 10),
                                         items: ["tightest"]))
            #expect(combined.slots[1].identity == .window(.codex2, .weekly) && !combined.slots[1].degraded)
        }
    }

    @Test("Nil and expired resets keep usage unchanged; the short tooltip leaves resets to the panel")
    func resets() {
        let unknown = resolve(input(codex: account(.codex, fiveHour: 80), items: ["codexFiveHour"]))
        #expect(unknown.slots[0].valueText == "80%" && !unknown.slots[0].degraded)
        #expect(unknown.tooltip.hasSuffix("\nCodex 1 · 5h 80%"))
        let expired = resolve(input(codex: account(.codex, fiveHour: 80, reset: now.addingTimeInterval(-60)), items: ["codexFiveHour"]))
        #expect(expired.slots[0].valueText == "80%" && !expired.slots[0].degraded)
        #expect(expired.tooltip.hasSuffix("\nCodex 1 · 5h 80%"))
        let future = resolve(input(codex: account(.codex, fiveHour: 80, reset: now.addingTimeInterval(7_200)), items: ["codexFiveHour"]))
        #expect(future.slots[0].valueText == "80%")
    }

    // MARK: Width categories and determinism

    @Test("Width category depends only on the selection, not value, winner or freshness")
    func widthCategories() {
        let a = resolve(input(codex: account(.codex, fiveHour: 9), codex2: account(.codex2, weekly: 5), items: ["tightest"]))
        let b = resolve(input(codex: account(.codex, fiveHour: 9, stale: true), codex2: account(.codex2, weekly: 100),
                              items: ["tightest"]))
        #expect(a.slots[0].identity == b.slots[0].identity)
        #expect(a.slots[0].windowField == b.slots[0].windowField && a.slots[0].provider == b.slots[0].provider)
        let claude5h = resolve(input(claude: account(.claude, fiveHour: 99, models: [("opus", "Opus", 3)]), items: ["tightest"]))
        #expect(claude5h.slots[0].windowField == .compact && claude5h.slots[0].modelName == nil)
    }

    @Test("Resolution is pure and deterministic")
    func determinism() {
        let value = input(codex: account(.codex, fiveHour: 50, weekly: 70), codex2: account(.codex2, weekly: 70),
                          claude: account(.claude, weekly: 80, models: [("opus", "Opus", 80)]),
                          items: legacyAll)
        #expect(resolve(value) == resolve(value))
    }
}

// MARK: - Store adapter

private final class AdapterClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock().now
    private var date = now
    func instantNow() -> ContinuousClock.Instant { lock.withLock { instant } }
    func dateNow() -> Date { lock.withLock { date } }
    func advance(_ seconds: Int) { lock.withLock { instant += .seconds(seconds); date += TimeInterval(seconds) } }
}

private final class AdapterStorage: SettingsStorage {
    static func upgraded() -> AdapterStorage {
        let storage = AdapterStorage()
        storage.values["pollInterval"] = 2.0
        return storage
    }
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

@MainActor
@Suite("Menu bar input adapter")
struct MenuBarAdapterTests {
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func stores(_ clock: AdapterClock, codexPercent: Double = 42) -> (ThreadStore, CodexUsageStore, ClaudeUsageStore, SettingsStore) {
        let threads = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
        )
        let codex = CodexUsageStore(clock: clock.instantNow, wallClock: clock.dateNow, probe: { _ in
            let at = clock.dateNow()
            return CodexUsageSnapshot(
                limitID: "codex",
                fiveHour: UsageWindow(durationMinutes: 300, usedPercent: codexPercent, resetsAt: nil, observedAt: at),
                weekly: nil, email: "secret-person@example.test", accountID: "acct-SECRET-123",
                receivedAt: at, codexVersion: "0.155.0\nINJECT", bankedResets: BankedResets(count: 3))
        }, homeCheck: { _ in true })
        let claude = ClaudeUsageStore(clock: clock.instantNow, wallClock: clock.dateNow, probe: {
            let at = clock.dateNow()
            return ClaudeUsageReading(
                fiveHour: .value(UsageWindow(durationMinutes: 300, usedPercent: 50, resetsAt: nil, observedAt: at)),
                weekly: .notReported,
                modelScoped: [ClaudeModelWindow(id: "opus", displayName: "Opus",
                                                window: UsageWindow(durationMinutes: 10_080, usedPercent: 60, resetsAt: nil, observedAt: at))],
                legacyModels: [:], account: ClaudeAccountInfo(email: "claude-secret@example.test", organization: "Org SECRET"),
                subscriptionType: "max", receivedAt: at, claudeVersion: "2.1.278")
        }, setupCheck: { .init(configExists: true, executableExists: true) })
        let settings = SettingsStore(storage: AdapterStorage.upgraded(), threadStore: threads, codexStore: codex, claudeStore: claude)
        return (threads, codex, claude, settings)
    }

    @Test("Adapter never passes emails, organizations or account ids; versions are sanitized")
    func privacy() async {
        let clock = AdapterClock()
        let (threads, codex, claude, settings) = stores(clock)
        defer { threads.stop() }
        codex.start(scheduleTimer: false)
        claude.start(scheduleTimer: false)
        await settle()
        settings.menuBarLimits = MenuBarLimit.migrate(legacyAll)
        settings.menuBarMode = .both
        settings.menuBarShowUsage = .always
        let input = MenuBarInputAdapter.input(threads: threads, codex: codex, claude: claude, settings: settings, now: clock.dateNow())
        let presentation = MenuBarReadoutFormatter.resolve(input)
        let everything = "\(input) \(presentation)"
        for secret in ["secret-person", "acct-SECRET", "claude-secret", "Org SECRET", "INJECT\n", "\nINJECT"] {
            #expect(!everything.contains(secret), "\(secret)")
        }
        #expect(input.codex.bankedResets?.count == 3)
        // The short tooltip names accounts by their menu bar names and leaves resets to the panel.
        #expect(!presentation.tooltip.contains("banked") && presentation.tooltip.contains("\nCodex 1 · "))
        #expect(input.codex.source == "Codex app-server, version 0.155.0INJECT")
        #expect(presentation.slots.contains { $0.identity == .window(.claude, .model("opus")) })
        codex.stop()
        claude.stop()
    }

    @Test("Codex is stale at 620 s and Claude only above 625 s at the default cadence")
    func cadenceBoundaries() async {
        let clock = AdapterClock()
        let (threads, codex, claude, settings) = stores(clock)
        defer { threads.stop() }
        codex.start(scheduleTimer: false)
        claude.start(scheduleTimer: false)
        await settle()
        func current() -> MenuBarInput {
            MenuBarInputAdapter.input(threads: threads, codex: codex, claude: claude, settings: settings, now: clock.dateNow())
        }
        clock.advance(619)
        #expect(!current().codex.accountStale)
        clock.advance(1)
        #expect(current().codex.accountStale)
        clock.advance(5)
        #expect(!current().claude.accountStale)
        clock.advance(1)
        #expect(current().claude.accountStale)
        codex.stop()
        claude.stop()
    }

    @Test("Staleness follows each store's effective cadence, including low battery")
    func effectiveCadence() async {
        for cadence in [600.0, 900, 1_800, 3_600] {
            let clock = AdapterClock()
            let (threads, codex, claude, settings) = stores(clock)
            defer { threads.stop() }
            codex.cadence = cadence
            claude.cadence = cadence
            codex.start(scheduleTimer: false)
            claude.start(scheduleTimer: false)
            await settle()
            func current() -> MenuBarInput {
                MenuBarInputAdapter.input(threads: threads, codex: codex, claude: claude, settings: settings, now: clock.dateNow())
            }
            clock.advance(Int(2 * cadence + 19))
            #expect(!current().codex.accountStale && !current().claude.accountStale)
            clock.advance(1)
            #expect(current().codex.accountStale && !current().claude.accountStale)
            clock.advance(6)
            #expect(current().claude.accountStale)
            codex.stop()
            claude.stop()
        }
    }

    @Test("Aging alone changes the conditional display; the formatter erases nothing")
    func agingShowsStale() async {
        let clock = AdapterClock()
        let (threads, codex, claude, settings) = stores(clock, codexPercent: 20)
        defer { threads.stop() }
        codex.start(scheduleTimer: false)
        await settle()
        settings.menuBarMode = .both
        settings.menuBarLimits = MenuBarLimit.migrate(["codexFiveHour"])
        func slots() -> [MenuBarSlot] {
            MenuBarReadoutFormatter.resolve(MenuBarInputAdapter.input(
                threads: threads, codex: codex, claude: claude, settings: settings, now: clock.dateNow())).slots
        }
        settings.menuBarShowUsage = .atLeast75
        #expect(slots().isEmpty)
        clock.advance(620)
        #expect(slots().map(\.valueText) == ["20%"])
        #expect(slots().first?.degraded == true)
        #expect(codex.row(for: .codex).snapshot?.fiveHour?.usedPercent == 20)
        codex.stop()
    }
}

extension MenuBarReadoutTests {
    @Test("Highest used expands in account order; compact winners keep identity without model text")
    func perAccountTightest() {
        let codex = account(.codex, fiveHour: 90, weekly: 20)
        let codex2 = account(.codex2, weekly: 80)
        let claude = account(.claude, fiveHour: 20, models: [("opus", "Opus", 95)])
        let perAccount = resolve(input(codex: codex, codex2: codex2, claude: claude, items: ["tightest"]))
        #expect(perAccount.slots.map(\.identity) == [.window(.codex, .fiveHour), .window(.codex2, .weekly), .window(.claude, .model("opus"))])
        #expect(perAccount.slots.allSatisfy { $0.windowField == .compact && $0.modelName == nil })
        let explicit = resolve(input(codex: codex, codex2: codex2, claude: claude,
                                     items: ["codexWeekly", "codex2Weekly", "claudeFiveHour", "tightest"]))
        #expect(explicit.slots.map(\.identity) == [.window(.codex, .weekly), .window(.codex, .fiveHour),
                                                .window(.codex2, .weekly), .window(.claude, .fiveHour), .window(.claude, .model("opus"))])
        #expect(explicit.slots[2].selections == [MenuBarLimit(.codex2, .window(.weekly)), MenuBarLimit(.codex2, .highest)])
        let recommended = resolve(input(codex: codex, codex2: codex2, claude: claude))
        #expect(recommended.slots.map(\.identity) == [.window(.codex, .fiveHour), .window(.claude, .fiveHour)])
        #expect(recommended.slots.allSatisfy { $0.windowField == .compact })
    }

    @Test("Non-numeric states bypass filters and retain account identity")
    func stateFilters() {
        for show in MenuBarShowUsage.allCases {
            do {
                let checking = resolve(input(codex: MenuBarAccountInput(account: .codex, availability: .checking),
                                             items: ["tightest"], show: show))
                #expect(checking.slots.map(\.valueText) == ["…"])
                let failed = resolve(input(codex: account(.codex, hasReading: false, failure: "Login required"),
                                           items: ["tightest"], show: show))
                #expect(failed.slots.map(\.valueText) == ["!"])
                #expect(failed.slots.first?.identity == .window(.codex, .fiveHour))
                #expect(resolve(input(items: ["tightest"], show: show)).slots.isEmpty)
                let missing = resolve(input(codex2: account(.codex2, weekly: 90), items: ["codex2FiveHour"], show: show))
                #expect(missing.slots.isEmpty && missing.tooltip.contains("\nCodex 2 · 5h not reported (weekly not substituted)"))
            }
        }
    }
}


extension MenuBarReadoutTests {
    @Test("UI3 modes and healthy highest-used explanation")
    func ui3Contract() {
        #expect(MenuBarMode.allCases.map(\.label) == ["Agent status", "Usage limits", "Both"])
        #expect(MenuBarMode(rawValue: "usage") != nil)
        let result = resolve(input(claude: account(.claude, fiveHour: 0, weekly: 18,
            models: [("spark", "Spark", 72)]), items: ["tightest"]))
        #expect(result.tooltip.hasSuffix("\nClaude · highest: Spark weekly 72%"))
        #expect(!result.tooltip.contains("not set up"))
    }
}

extension MenuBarReadoutTests {
    @Test("Usage hides every live glyph/count; Both shows active or unknown status; empty usage stays clickable")
    func modeMatrix() {
        for mode in MenuBarMode.allCases {
            for state in [AggregateState.working, .waiting, .idle, .unknown] {
                for waiting in [0, 1, 2, 100] {
                    for countSetting in MenuBarWaitingCount.allCases {
                        let live = mode == .status || (mode == .both && (state == .working || state == .waiting || state == .unknown))
                        for (items, show, codex) in [
                            (["codexFiveHour"], MenuBarShowUsage.always, account(.codex, fiveHour: 20)),
                            ([String](), .always, account(.codex, fiveHour: 20)),
                            (["codexFiveHour"], .atLeast75, account(.codex, fiveHour: 20)),
                            (["codexFiveHour"], .always, notSetUp(.codex)),
                            (["codexFiveHour"], .always, account(.codex, weekly: 80)),
                        ] {
                            let p = resolve(input(codex: codex, items: items, mode: mode, show: show,
                                waitingCount: countSetting, aggregate: state,
                                counts: AttentionCounts(working: 0, waiting: waiting, unknown: 0)))
                            #expect(p.showsStatus == (live || p.slots.isEmpty))
                            #expect(p.count == (live && state == .waiting && waiting >= 2 && countSetting == .whenTwoOrMore
                                ? MenuBarText.count(waiting) : nil))
                            #expect(p.symbolName == (live ? state : .idle).systemSymbolName)
                            if mode == .status { #expect(p.slots.isEmpty) }
                            if waiting > 0 { #expect(p.tooltip.contains("\(waiting) waiting")) }
                        }
                    }
                }
            }
        }
    }

    @Test("Shared winner matches the compact slot and tooltip, including retained ties and invalid inputs")
    func sharedWinner() {
        for stale in [false, true] {
            let claude = account(.claude, fiveHour: 0, weekly: 18, models: [("spark", "Spark", 72)], stale: stale)
            let winner = MenuBarReadoutFormatter.highestUsed(claude)
            let p = resolve(input(claude: claude, items: ["tightest"]))
            #expect(winner?.kind == .model("spark") && winner?.percent == 72)
            #expect(p.slots.first?.identity == .window(.claude, .model("spark")))
            #expect(p.slots.first?.modelName == nil)
            #expect(p.tooltip.hasSuffix(stale ? "\nClaude · highest: Spark weekly last known 72% · 1m ago · stale" : "\nClaude · highest: Spark weekly 72%"))
        }
        var retained = account(.claude, weekly: 72, models: [("spark", "Spark", 72)])
        retained.windows[0].window = window(72, age: 120)
        #expect(MenuBarReadoutFormatter.highestUsed(retained)?.kind == .model("spark"))
        #expect(MenuBarReadoutFormatter.highestUsed(notSetUp(.claude)) == nil)
        #expect(MenuBarReadoutFormatter.highestUsed(account(.claude, fiveHour: .nan, weekly: -1)) == nil)
    }
}

// MARK: - Per-limit selection (B43)

@MainActor
@Suite("Menu bar limits")
struct MenuBarLimitTests {
    private func limit(_ raw: String) -> MenuBarLimit { MenuBarLimit(rawValue: raw)! }

    @Test("The full legacy table migrates, including aliases, empty, invalid and absent")
    func migrationTable() {
        let table: [String: [String]] = [
            "codexFiveHour": ["codex:fiveHour"], "codexWeekly": ["codex:weekly"],
            "codex2FiveHour": ["codex2:fiveHour"], "codex2Weekly": ["codex2:weekly"],
            "claudeFiveHour": ["claude:fiveHour"], "claudeWeekly": ["claude:weekly"],
            "claudeOpusWeekly": ["claude:model:opus"],
            "tightest": ["codex:highest", "codex2:highest", "claude:highest", "claude2:highest"],
            "tightestCodex": ["codex:highest", "codex2:highest", "claude:highest", "claude2:highest"],
            "tightestClaude": ["codex:highest", "codex2:highest", "claude:highest", "claude2:highest"],
        ]
        for (legacy, raws) in table {
            #expect(MenuBarLimit.migrate([legacy]) == Dictionary(uniqueKeysWithValues: raws.map { (limit($0), nil) }), "\(legacy)")
        }
        #expect(MenuBarLimit.migrate([String]()).isEmpty)
        for bad in [nil, "tightest", [1], ["codexFiveHour", "bogus"]] as [Any?] {
            #expect(MenuBarLimit.migrate(bad) == MenuBarLimit.defaultSelection)
        }
        #expect(MenuBarLimit.defaultSelection.keys.map(\.rawValue).sorted() == ["claude:fiveHour", "codex2:fiveHour", "codex:fiveHour"])
    }

    @Test("devin:weekly round-trips as a menu-bar limit")
    func devinWeekly() {
        let weekly = MenuBarLimit(.devin, .window(.weekly))
        #expect(weekly.rawValue == "devin:weekly" && limit("devin:weekly") == weekly)
        #expect(MenuBarLimit(rawValue: "devin:highest") == MenuBarLimit(.devin, .highest))
        #expect(MenuBarLimit(rawValue: "devin:bucket:gemini-5h") == nil)
        #expect(MenuBarLimit.load(["devin:weekly": "atLeast75"]) == [weekly: .atLeast75])
        #expect(MenuBarLimit(.antigravity, .highest) < weekly)
    }

    @Test("Stored entries are checked one by one; a present key wins, even empty")
    func perEntry() {
        let stored: [String: Any] = ["codex:weekly": "atLeast75", "claude:model:fable": "default",
                                     "nobody:weekly": "default", "codex:monthly": "default", "claude:model:": "default",
                                     "codex2:highest": "sometimes", "claude:fiveHour": 3]
        #expect(MenuBarLimit.load(stored) == [limit("codex:weekly"): .atLeast75, limit("claude:model:fable"): nil])
        #expect(MenuBarLimit.load([String: String]())?.isEmpty == true)
        #expect(MenuBarLimit.load(["codexFiveHour"]) == nil)
        for raw in ["codex:fiveHour", "codex2:weekly", "claude:highest", "claude:model:opus 4.1"] {
            #expect(limit(raw).rawValue == raw)
        }
        #expect([limit("claude:highest"), limit("codex2:weekly"), limit("claude:model:a"), limit("codex:highest"),
                 limit("claude:fiveHour")].sorted().map(\.rawValue)
                == ["codex:highest", "codex2:weekly", "claude:fiveHour", "claude:model:a", "claude:highest"])
    }

    @Test("Load writes nothing; the old key is never touched")
    func noWriteOnLoad() {
        let storage = ClarityStorage()
        storage.values = ["menuBarUsageItems": ["codex2Weekly"]]
        let f = ClarityFixture()
        defer { f.stop() }
        let settings = SettingsStore(storage: storage, threadStore: f.threads, codexStore: f.codex, claudeStore: f.claude)
        #expect(settings.menuBarLimits == [limit("codex2:weekly"): nil])
        #expect(Set(storage.values.keys).subtracting(accountDefaultsMigrationKeys) == ["menuBarUsageItems"])
        settings.setRule(.atLeast50, for: limit("codex2:weekly"))
        #expect(storage.values["menuBarUsageItems"] as? [String] == ["codex2Weekly"])
        #expect(storage.values["menuBarLimits"] as? [String: String] == ["codex2:weekly": "atLeast50"])
    }

    private func resolve(_ codex: MenuBarAccountInput, _ codex2: MenuBarAccountInput = MenuBarAccountInput(account: .codex2, availability: .notSetUp),
                         claude: MenuBarAccountInput = MenuBarAccountInput(account: .claude, availability: .notSetUp),
                         claude2: MenuBarAccountInput? = nil,
                         limits: MenuBarLimit.Selection, show: MenuBarShowUsage = .always,
                         also: MenuBarHighestAlso = .nothingElse) -> MenuBarPresentation {
        MenuBarReadoutFormatter.resolve(MenuBarInput(aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
            codex: codex, codex2: codex2, claude: claude, claude2: claude2,
            preferences: MenuBarPreferences(mode: .usage, limits: limits, showUsage: show, highestAlso: also), now: now))
    }

    @Test("Highest used also shows the account's other limits at or above its threshold, in window order")
    func highestAlso() {
        let off = MenuBarAccountInput(account: .codex, availability: .notSetUp)
        let claude = account(.claude, fiveHour: 40, weekly: 95, models: [("opus", "Opus", 92), ("sonnet", "Sonnet", 50)])
        let highest: MenuBarLimit.Selection = [limit("claude:highest"): nil]
        #expect(resolve(off, claude: claude, limits: highest).slots.map(\.identity) == [.window(.claude, .weekly)])
        let ninety = resolve(off, claude: claude, limits: highest, also: .atLeast90)
        #expect(ninety.slots.map(\.identity) == [.window(.claude, .weekly), .window(.claude, .model("opus"))])
        #expect(ninety.slots.map(\.valueText) == ["95%", "92%"])
        #expect(ninety.slots.map(\.modelName) == [nil, "Opus"] && ninety.slots.allSatisfy { $0.selections == [limit("claude:highest")] })
        #expect(ninety.tooltip == "Vigil · All quiet\nClaude · highest: weekly 95%\nClaude · Opus weekly 92%")
        // Window order, not winner first; the 90.0 boundary counts, 89.9 does not.
        let hot = account(.claude, fiveHour: 90, weekly: 95, models: [("opus", "Opus", 89.9)])
        #expect(resolve(off, claude: hot, limits: highest, also: .atLeast90).slots.map(\.identity)
            == [.window(.claude, .fiveHour), .window(.claude, .weekly)])
        #expect(resolve(off, claude: claude, limits: highest, also: .atLeast75).slots.count == 2)
        // Another account's limits never join; an explicit tick merges with an also-shown limit.
        let codex = account(.codex, fiveHour: 99, weekly: 10)
        #expect(resolve(codex, claude: claude, limits: highest, also: .atLeast90).slots.count == 2)
        let merged = resolve(off, claude: claude, limits: [limit("claude:highest"): nil, limit("claude:model:opus"): nil], also: .atLeast90)
        #expect(merged.slots.map(\.identity) == [.window(.claude, .model("opus")), .window(.claude, .weekly)])
        #expect(merged.slots[0].selections == [limit("claude:model:opus"), limit("claude:highest")])
        // Claude 2 works the same, on its own account only.
        let second = account(.claude2, fiveHour: 91, weekly: 97)
        let both = resolve(off, claude: claude, claude2: second,
                           limits: [limit("claude2:highest"): nil], also: .atLeast90)
        #expect(both.slots.map(\.identity) == [.window(.claude2, .fiveHour), .window(.claude2, .weekly)])
        #expect(both.slots.map(\.tag) == ["2", "2"])
    }

    @Test("A small calendar marks weekly values and model values shown without a name; never 5-hour")
    func weeklyMark() {
        let off = MenuBarAccountInput(account: .codex, availability: .notSetUp)
        let claude = account(.claude, fiveHour: 40, weekly: 60, models: [("opus", "Opus", 92)])
        let explicit = resolve(off, claude: claude, limits: [limit("claude:fiveHour"): nil, limit("claude:weekly"): nil,
                                                             limit("claude:model:opus"): nil])
        #expect(explicit.slots.map(\.markKind) == [.fiveHour, .weekly, .weekly])
        let winner = resolve(off, claude: claude, limits: [limit("claude:highest"): nil])
        #expect(winner.slots.map(\.identity) == [.window(.claude, .model("opus"))])
        #expect(winner.slots.map(\.markKind) == [.weekly])
        let codexWeekly = resolve(account(.codex, fiveHour: 10, weekly: 30), limits: [limit("codex:highest"): nil])
        #expect(codexWeekly.slots.map(\.markKind) == [.weekly])
        let failing = resolve(account(.codex, hasReading: false, failure: "x"), limits: [limit("codex:highest"): nil])
        #expect(failing.slots.map(\.valueText) == ["!"])
        // A "!" has no reading, so no marker, even with both markers on.
        #expect(failing.slots.map(\.markKind) == [nil])
        var markersOn = MenuBarInput(aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
            codex: account(.codex, hasReading: false, failure: "x"), codex2: notSetUp(.codex2), claude: notSetUp(.claude),
            preferences: MenuBarPreferences(limits: [limit("codex:highest"): nil]), now: now)
        markersOn.preferences.fiveHourMarker = true
        markersOn.preferences.weeklyMarker = true
        let bang = MenuBarReadoutFormatter.resolve(markersOn)
        #expect(bang.slots.map(\.valueText) == ["!"])
        #expect(bang.slots.map { bang.limitMarker(for: $0) } == [nil])
        markersOn.preferences.limits = [limit("codex:fiveHour"): nil, limit("codex:weekly"): nil]
        let explicitBang = MenuBarReadoutFormatter.resolve(markersOn)
        #expect(explicitBang.slots.map(\.valueText) == ["!", "!"])
        #expect(explicitBang.slots.map { explicitBang.limitMarker(for: $0) } == [nil, nil])
        let help = MenuBarHelpDescription.lines(explicitBang).map(\.text).joined()
        #expect(!help.contains("The small clock") && !help.contains("The small calendar"))
        // A Highest used "…" stands for the whole account, so no marker; an explicit "…" keeps its own.
        markersOn.codex = MenuBarAccountInput(account: .codex, availability: .checking)
        markersOn.preferences.limits = [limit("codex:highest"): nil]
        let reading = MenuBarReadoutFormatter.resolve(markersOn)
        #expect(reading.slots.map(\.valueText) == ["…"])
        #expect(reading.slots.map { reading.limitMarker(for: $0) } == [nil])
        let readingHelp = MenuBarHelpDescription.lines(reading).map(\.text).joined()
        #expect(!readingHelp.contains("The small clock") && !readingHelp.contains("The small calendar"))
        markersOn.preferences.limits = [limit("codex:fiveHour"): nil, limit("codex:weekly"): nil]
        let explicitReading = MenuBarReadoutFormatter.resolve(markersOn)
        #expect(explicitReading.slots.map(\.valueText) == ["…", "…"])
        #expect(explicitReading.slots.map { explicitReading.limitMarker(for: $0) } == [.fiveHour, .weekly])
    }

    @Test("Each limit uses its own rule, at the 75.0 boundary")
    func perLimitThreshold() {
        for (value, shown) in [(74.9, false), (75.0, true)] {
            let p = resolve(account(.codex, fiveHour: value, weekly: 10),
                            limits: [limit("codex:fiveHour"): .atLeast75, limit("codex:weekly"): nil])
            #expect(p.slots.map(\.identity) == (shown ? [.window(.codex, .fiveHour), .window(.codex, .weekly)] : [.window(.codex, .weekly)]))
            #expect(p.tooltip.contains("Codex 1 · 5h hidden below 75% (now 74.9%)") == !shown)
        }
        let byDefault = resolve(account(.codex, fiveHour: 60), limits: [limit("codex:fiveHour"): nil], show: .atLeast75)
        #expect(byDefault.slots.isEmpty)
        let overridden = resolve(account(.codex, fiveHour: 60), limits: [limit("codex:fiveHour"): .always], show: .atLeast75)
        #expect(overridden.slots.map(\.valueText) == ["60%"])
    }

    @Test("A merged slot shows when any of its rules says show")
    func mergedMixedRules() {
        let codex = account(.codex, fiveHour: 60, weekly: 10)
        let p = resolve(codex, limits: [limit("codex:fiveHour"): .atLeast75, limit("codex:highest"): .always])
        #expect(p.slots.count == 1 && p.slots[0].identity == .window(.codex, .fiveHour))
        #expect(p.slots[0].selections == [limit("codex:highest")])
        let hidden = resolve(codex, limits: [limit("codex:fiveHour"): .atLeast75, limit("codex:highest"): .atLeast90])
        #expect(hidden.slots.isEmpty)
    }

    @Test("Highest used resolves only its own account")
    func perAccountHighest() {
        let p = resolve(account(.codex, fiveHour: 10), account(.codex2, weekly: 90),
                        claude: account(.claude, fiveHour: 50), limits: [limit("codex2:highest"): nil])
        #expect(p.slots.map(\.identity) == [.window(.codex2, .weekly)])
        let notSetUp = resolve(account(.codex, fiveHour: 10), limits: [limit("codex2:highest"): nil])
        #expect(notSetUp.slots.isEmpty)
    }

    @Test("A saved model that isn't reported shows nothing and says so")
    func unreportedModel() {
        let p = resolve(MenuBarAccountInput(account: .codex, availability: .notSetUp),
                        claude: account(.claude, fiveHour: 5, models: [("sonnet", "Sonnet", 40)]),
                        limits: [limit("claude:model:fable"): nil])
        #expect(p.slots.isEmpty)
        #expect(p.tooltip.contains("Fable weekly not reported"))
    }

    @Test("The panel's Highest used note follows claude:highest")
    func panelNoteFlag() {
        let f = ClarityFixture()
        defer { f.stop() }
        f.settings.menuBarLimits = MenuBarLimit.defaultSelection
        #expect(!f.settings.menuBarLimits.keys.contains(MenuBarLimit(.claude, .highest)))
        f.settings.toggle(MenuBarLimit(.claude, .highest))
        #expect(f.settings.menuBarLimits.keys.contains(MenuBarLimit(.claude, .highest)))
    }
}

@Suite("Menu bar help: live description")
struct MenuBarHelpDescriptionTests {
    private func texts(_ input: MenuBarInput) -> [String] {
        MenuBarHelpDescription.lines(resolve(input)).map(\.text)
    }

    private func with(_ base: MenuBarInput, _ limits: MenuBarLimit.Selection, also: MenuBarHighestAlso = .atLeast75,
                      show: MenuBarShowUsage = .always) -> MenuBarInput {
        var result = base
        result.preferences = MenuBarPreferences(limits: limits, showUsage: show, highestAlso: also)
        return result
    }

    private let highest: MenuBarLimit.Selection = [MenuBarLimit(.codex, .highest): nil]
    private let winner = " Shown by Highest used: it is the account’s highest percentage used."
    private let other = " Also shown because it is at or above your Also show others percentage."

    @Test("Each visible slot gets one plain sentence, then the badges")
    func slots() {
        let lines = texts(input(
            codex: account(.codex, fiveHour: 13), codex2: account(.codex2, weekly: 33), claude: account(.claude, fiveHour: 2),
            items: ["codexFiveHour", "codex2Weekly", "claudeFiveHour"], aggregate: .idle
        ))
        #expect(lines == [
            "Codex 1: 13% of its 5-hour limit used.",
            "Codex 2: 33% of its weekly limit used. The small calendar means weekly.",
            "Claude: 2% of its 5-hour limit used.",
            "The small 1 and 2 by a logo are account badges. They tell your accounts apart. Change them in Settings › Accounts.",
        ])
    }

    @Test("Agent status: live activity, the stand-in icon, and why no limits show")
    func status() {
        let live = MenuBarHelpDescription.lines(resolve(input(
            codex: account(.codex, fiveHour: 13), mode: .status, aggregate: .waiting,
            counts: AttentionCounts(working: 0, waiting: 3, unknown: 0))))
        #expect(live.map(\.term) == [.status, .text("No limits")])
        #expect(live.map(\.text) == [
            "Agent status: an agent needs you. The 3 is how many agents need you.",
            "Menu bar shows is set to Agent status, so usage limits appear only in the panel.",
        ])

        // Nothing reported and agents idle: the icon only stands in.
        #expect(texts(input(items: ["codexFiveHour"], aggregate: .idle)) == [
            "The Vigil icon is shown because no usage limits are visible.",
            "The selected limits are not currently reported, or their accounts aren’t set up.",
        ])
        #expect(texts(input(codex: account(.codex, fiveHour: 40), items: ["codexFiveHour"], show: .staleOrFailing, aggregate: .idle)).last
                == "Your display rule shows limits only when readings are out of date or unavailable.")
        #expect(texts(input(codex: account(.codex, fiveHour: 40), items: ["codexFiveHour"], show: .atLeast75, aggregate: .idle)).last
                == "The selected limits are below the percentage set in Show usage.")
        #expect(texts(input(items: [], aggregate: .idle)).last == "No limits are selected under Usage Limits.")
    }

    @Test("Stale, failing and model slots say so")
    func states() {
        let stale = texts(input(codex: account(.codex, fiveHour: 40, stale: true), items: ["codexFiveHour"], aggregate: .idle))
        #expect(stale.first == "Codex 1: 40% of its 5-hour limit used. Dimmed because this is the last known value, not a current one.")

        let failing = texts(input(codex: account(.codex, hasReading: false, failure: "Codex didn’t answer"),
                                  items: ["codexFiveHour"], aggregate: .idle))
        #expect(failing.first == "Codex 1: its 5-hour limit can’t be read right now.")

        let model = with(input(claude: account(.claude, models: [("fable", "Fable", 55)]), aggregate: .idle),
                         [MenuBarLimit(.claude, .window(.model("fable"))): nil])
        #expect(texts(model).first == "Claude: 55% of its Fable weekly limit used. The small calendar means weekly.")
    }

    @Test("Highest used follows the formatter: ties, retained values, explicit winners, placeholders, incomplete coverage")
    func highestUsed() {
        // Equal and fresh: the 5-hour limit wins by window order.
        let tie = texts(with(input(codex: account(.codex, fiveHour: 80, weekly: 80), aggregate: .idle), highest))
        #expect(tie.prefix(2) == [
            "Codex 1: 80% of its 5-hour limit used." + winner,
            "Codex 1: 80% of its weekly limit used. The small calendar means weekly." + other,
        ])

        // Equal, but the 5-hour value is retained from an earlier reading: the fresh weekly one wins,
        // dimmed because the retained sibling leaves coverage incomplete.
        let received = now.addingTimeInterval(-60)
        let retained = MenuBarAccountInput(account: .codex, age: 60, receivedAt: received, windows: [
            MenuBarWindowInput(kind: .fiveHour, window: UsageWindow(durationMinutes: 300, usedPercent: 80, resetsAt: nil,
                                                                    observedAt: received.addingTimeInterval(-600))),
            MenuBarWindowInput(kind: .weekly, window: UsageWindow(durationMinutes: 10_080, usedPercent: 80, resetsAt: nil,
                                                                  observedAt: received)),
        ])
        let fresh = texts(with(input(codex: retained, aggregate: .idle), highest))
        #expect(fresh[0].hasSuffix(other))
        #expect(fresh[1] == "Codex 1: 80% of its weekly limit used. The small calendar means weekly. Dimmed because this value "
                + "may be out of date, or some limits could not be checked." + winner)

        // The winner is also selected on its own: still named the winner.
        var both = highest
        both[MenuBarLimit(.codex, .window(.fiveHour))] = nil
        let explicit = texts(with(input(codex: account(.codex, fiveHour: 90, weekly: 80), aggregate: .idle), both))
        #expect(explicit.prefix(2) == [
            "Codex 1: 90% of its 5-hour limit used." + winner,
            "Codex 1: 80% of its weekly limit used. The small calendar means weekly." + other,
        ])

        // A fresh winner beside an invalid limit is dimmed for incomplete coverage.
        let invalid = texts(with(input(codex: account(.codex, fiveHour: 50, weekly: -1), aggregate: .idle), highest))
        #expect(invalid.first == "Codex 1: 50% of its 5-hour limit used. Dimmed because this value may be out of date, "
                + "or some limits could not be checked." + winner)

        // Placeholders speak for the account, not its 5-hour limit.
        let failing = texts(with(input(codex: account(.codex, hasReading: false, failure: "Codex didn’t answer"), aggregate: .idle), highest))
        #expect(failing.first == "Codex 1: usage can’t be read right now.")
        let reading = texts(with(input(codex: account(.codex, availability: .checking, hasReading: false), aggregate: .idle), highest))
        #expect(reading.first == "Codex 1: reading usage.")
    }
}

extension MenuBarReadoutTests {
    @Test("Marker toggles preserve tooltip and follow the resolved window")
    func limitMarkers() throws {
        let limits = MenuBarLimit.migrate(["codexFiveHour", "codexWeekly", "claudeOpusWeekly"])
        var input = MenuBarInput(aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
            codex: account(.codex, fiveHour: 20, weekly: 80), codex2: notSetUp(.codex2),
            claude: account(.claude, models: [("opus", "Opus", 90)]),
            preferences: MenuBarPreferences(limits: limits), now: now)
        let baseline = MenuBarReadoutFormatter.resolve(input)
        for five in [false, true] {
            for weekly in [false, true] {
                for position in MenuBarMarkerPosition.allCases {
                    input.preferences.fiveHourMarker = five
                    input.preferences.weeklyMarker = weekly
                    input.preferences.markerPosition = position
                    let p = MenuBarReadoutFormatter.resolve(input)
                    #expect(p.tooltip == baseline.tooltip)
                    #expect(p.accessibilityValue == baseline.accessibilityValue)
                    #expect(p.markerPosition == position)
                    #expect(p.slots.map { p.limitMarker(for: $0) } == [five ? .fiveHour : nil, weekly ? .weekly : nil, weekly ? .weekly : nil])
                    let lines = MenuBarHelpDescription.lines(p).map(\.text).joined()
                    #expect(lines.contains("The small clock means 5-hour.") == five)
                    #expect(lines.contains("The small calendar means weekly.") == weekly)
                }
            }
        }
    }
}


extension MenuBarReadoutTests {
    @Test("Marker scope checks the configured row, including Highest and merged slots")
    func markerScope() {
        let five = MenuBarLimit(.codex, .window(.fiveHour))
        let weekly = MenuBarLimit(.codex, .window(.weekly))
        let highest = MenuBarLimit(.codex, .highest)
        var input = MenuBarInput(aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
            codex: account(.codex, fiveHour: 95, weekly: 92), codex2: notSetUp(.codex2),
            claude: notSetUp(.claude), preferences: MenuBarPreferences(), now: now)
        for scope in MenuBarMarkerScope.allCases {
            for ownRule in [MenuBarShowUsage.always, .atLeast50, .atLeast75, .atLeast90, .staleOrFailing] {
                input.codex = account(.codex, fiveHour: 95, weekly: 92, stale: true)
                input.preferences = MenuBarPreferences(limits: [five: nil, weekly: ownRule],
                    fiveHourMarker: true, weeklyMarker: true, markerScope: scope)
                let p = MenuBarReadoutFormatter.resolve(input)
                #expect(p.slots.map { p.limitMarker(for: $0) } == [scope == .allLimits ? .fiveHour : nil, .weekly])
                let help = MenuBarHelpDescription.lines(p).map(\.text).joined()
                #expect(help.contains("The small clock means 5-hour.") == (scope == .allLimits))
                #expect(help.contains("The small calendar means weekly."))
                input.preferences.fiveHourMarker = false
                input.preferences.weeklyMarker = false
                let off = MenuBarReadoutFormatter.resolve(input)
                #expect(off.slots.allSatisfy { off.limitMarker(for: $0) == nil })
            }
            for rule: MenuBarShowUsage? in [nil, .always] {
                input.preferences = MenuBarPreferences(limits: [highest: rule], fiveHourMarker: true,
                    markerScope: scope, highestAlso: .atLeast90)
                let p = MenuBarReadoutFormatter.resolve(input)
                let marked = scope == .allLimits || rule != nil
                #expect(p.slots.map { p.limitMarker(for: $0) } == [marked ? .fiveHour : nil, marked ? .weekly : nil])
            }
        }
        input.preferences = MenuBarPreferences(limits: [highest: nil, weekly: .always],
            fiveHourMarker: true, markerScope: .ownRule, highestAlso: .atLeast90)
        let merged = MenuBarReadoutFormatter.resolve(input)
        #expect(merged.slots.count == 2)
        for slot in merged.slots {
            #expect(merged.limitMarker(for: slot) == (slot.identity == .window(.codex, .weekly) ? .weekly : nil))
        }
        // A hidden override must not mark a slot contributed only by a Default row.
        input.codex = account(.codex, fiveHour: 95, weekly: 80)
        input.preferences.limits = [highest: nil, weekly: .atLeast90]
        input.preferences.highestAlso = .atLeast75
        let hidden = MenuBarReadoutFormatter.resolve(input)
        #expect(hidden.slots.allSatisfy { hidden.limitMarker(for: $0) == nil })
        for availability in [UsageAvailability.checking, .present] {
            input.codex = account(.codex, availability: availability, hasReading: false,
                failure: availability == .present ? "Unavailable" : nil)
            input.preferences.limits = [highest: .always]
            let placeholder = MenuBarReadoutFormatter.resolve(input)
            #expect(placeholder.slots.count == 1)
            #expect(placeholder.slots.allSatisfy { placeholder.limitMarker(for: $0) == nil })
        }
    }
}

@MainActor
@Suite("Named window modes")
struct NamedWindowModeTests {
    private func makeInput(_ windows: [MenuBarWindowInput], account: AccountRef = .antigravity) -> MenuBarInput {
        var value = input(mode: .usage)
        let source = MenuBarAccountInput(account: account, receivedAt: now.addingTimeInterval(-60), windows: windows)
        if account == .antigravity { value.antigravity = source } else { value.claude = source }
        value.preferences.limits = Dictionary(uniqueKeysWithValues: windows.map { (MenuBarLimit(account, .window($0.kind)), nil as MenuBarShowUsage?) })
        return value
    }
    @Test func collisionsMarkersRulesAndSemantics() {
        let windows: [MenuBarWindowInput] = [
            .init(kind: .bucket("gemini-5h"), name: "Gemini · 5 hours", window: window(40, minutes: 300)),
            .init(kind: .bucket("gemini-weekly"), name: "Gemini · weekly", window: window(80, minutes: 10080)),
            .init(kind: .bucket("gemini-argon-x"), name: "Argon · weekly", window: window(90, minutes: 10080))]
        var value = makeInput(windows)
        value.preferences.fiveHourMarker = true
        value.preferences.weeklyMarker = true
        for labels in MenuBarLabelStyle.allCases {
            value.preferences.labels = labels
            let p = resolve(value)
            #expect(p.slots.map(\.modelName) == [nil, "Argon", "Gemini"])
            #expect(p.slots.allSatisfy { $0.limitLabel?.contains(" · ") == true })
            value.preferences.windowNames = .never
            let hidden = resolve(value)
            #expect(hidden.slots.allSatisfy { $0.modelName == nil })
            #expect(hidden.tooltip == p.tooltip && hidden.accessibilityValue == p.accessibilityValue)
            #expect(MenuBarHelpDescription.lines(hidden).map(\.text).joined().contains("Argon · weekly"))
            var stripped = p
            for i in stripped.slots.indices { stripped.slots[i].modelName = nil }
            #expect(MenuBarImageRenderer.length(for: hidden) == MenuBarImageRenderer.length(for: stripped))
            #expect(MenuBarImageRenderer.image(for: hidden, height: 22).tiffRepresentation == MenuBarImageRenderer.image(for: stripped, height: 22).tiffRepresentation)
            value.preferences.windowNames = .whenAmbiguous
        }
        value.preferences.weeklyMarker = false
        value.preferences.fiveHourMarker = false
        #expect(resolve(value).slots.allSatisfy { $0.modelName != nil })
        value.preferences.showUsage = .atLeast90
        #expect(resolve(value).slots.map(\.modelName) == [nil])
        value.preferences.showUsage = .always
        value.preferences.limits = [.init(.antigravity, .highest): nil, .init(.antigravity, .window(.bucket("gemini-argon-x"))): nil]
        #expect(resolve(value).slots.count == 1 && resolve(value).slots.first?.modelName == nil)
        value.preferences.highestAlso = .atLeast75
        #expect(resolve(value).slots.count == 2 && resolve(value).slots.allSatisfy { $0.modelName != nil })
    }
    @Test func fableAccountsDashAndMarkerScope() {
        var value = makeInput([.init(kind: .model("fable"), name: "Fable", window: window(90, minutes: 10080))], account: .claude)
        value.claude2 = MenuBarAccountInput(account: .claude2, receivedAt: now, windows: value.claude.windows)
        value.preferences.limits.updateValue(nil, forKey: .init(.claude2, .window(.model("fable"))))
        #expect(resolve(value).slots.map(\.modelName) == [nil, nil])
        #expect(resolve(value).slots.map(\.tag) == [nil, "2"])
        value.preferences.limits.updateValue(nil, forKey: .init(.claude, .window(.weekly)))
        value.claude.windows.append(.init(kind: .weekly, window: window(50, minutes: 10080)))
        #expect(resolve(value).slots.first { $0.limitLabel == "Fable" }?.modelName == "Fable")
        value.preferences.markerScope = .ownRule
        value.preferences.limits[.init(.claude, .window(.model("fable")))] = .atLeast75
        // Only Fable has a marker, so the two Claude slots are distinct.
        #expect(resolve(value).slots.allSatisfy { $0.modelName == nil })
        value = makeInput([])
        value.preferences.limits = [.init(.antigravity, .window(.bucket("gemini-5h"))): nil]
        value.preferences.windowNames = .never
        let dash = resolve(value)
        #expect(dash.slots.first?.limitLabel == "Gemini · Window unknown")
        #expect(MenuBarHelpDescription.lines(dash).map(\.text).joined().contains("Gemini · Window unknown"))
        #expect(MenuBarLimit(.antigravity, .window(.bucket("gemini-5h"))).menuLabel() == "Gemini · Window unknown")
        value.claude = MenuBarAccountInput(account: .claude, failure: "Fixture")
        value.preferences.limits = [.init(.claude, .window(.model("fable"))): nil]
        #expect(resolve(value).slots.first?.limitLabel == "Fable")
        #expect(MenuBarHelpDescription.lines(resolve(value)).map(\.text).joined().contains("Fable weekly"))
    }
    @Test func persistedModeAndPresenterRedraw() async {
        let f = ClarityFixture(); defer { f.stop() }
        let storage = ClarityStorage.upgraded()
        let settings = SettingsStore(storage: storage, threadStore: f.threads, codexStore: f.codex, claudeStore: f.claude)
        #expect(settings.menuBarWindowNames == .whenAmbiguous)
        settings.menuBarMode = .usage
        f.claude.setEnabled(true)
        f.claude.seedForPreview(.init(fiveHour: .notReported, weekly: .value(window(50, minutes: 10080)), modelScoped: [.init(id: "fable", displayName: "Fable", window: window(80, minutes: 10080))], legacyModels: [:], account: ClaudeAccountInfo(), subscriptionType: nil, receivedAt: now, claudeVersion: nil))
        settings.menuBarLimits = [.init(.claude, .window(.weekly)): nil, .init(.claude, .window(.model("fable"))): nil]
        let presenter = MenuBarPresenter(threads: f.threads, codex: f.codex, claude: f.claude, settings: settings, now: { now }, scheduleTick: false)
        presenter.start(); defer { presenter.stop() }
        func waitUntil(_ condition: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        await waitUntil { presenter.presentation.slots.contains { $0.modelName == "Fable" } }
        #expect(presenter.presentation.slots.contains { $0.modelName == "Fable" })
        settings.menuBarWindowNames = .never
        await waitUntil { presenter.presentation.slots.allSatisfy { $0.modelName == nil } }
        #expect(presenter.presentation.slots.allSatisfy { $0.modelName == nil })
        let reloaded = SettingsStore(storage: storage, threadStore: f.threads, codexStore: f.codex, claudeStore: f.claude)
        #expect(reloaded.menuBarWindowNames == .never && reloaded.menuBarLimits == settings.menuBarLimits)
        #expect(SettingsStore.Key.all.contains("menuBarWindowNames"))
        storage.values["menuBarWindowNames"] = "invalid"
        let invalid = SettingsStore(storage: storage, threadStore: f.threads, codexStore: f.codex, claudeStore: f.claude)
        #expect(invalid.menuBarWindowNames == .whenAmbiguous)
    }
}

// MARK: - Short tooltip (2026-11-05)

@Suite("Menu bar short tooltip")
struct MenuBarShortTooltipTests {
    private func argon(_ percent: Double, age: TimeInterval = 60, stale: Bool = false) -> MenuBarAccountInput {
        MenuBarAccountInput(account: .antigravity, accountStale: stale, age: age, receivedAt: now.addingTimeInterval(-age), windows: [
            MenuBarWindowInput(kind: .bucket("gemini-argon-weekly"), name: "Argon · weekly", window: window(percent, age: age, minutes: 10_080)),
        ])
    }

    private func make(
        codex: MenuBarAccountInput = notSetUp(.codex), codex2: MenuBarAccountInput = notSetUp(.codex2),
        claude: MenuBarAccountInput = notSetUp(.claude), claude2: MenuBarAccountInput? = nil, antigravity: MenuBarAccountInput? = nil,
        devin: MenuBarAccountInput? = nil,
        limits: [String], mode: MenuBarMode = .both, awake: MenuBarAwake? = .keeping, health: MenuBarThreadHealth = .healthy
    ) -> MenuBarPresentation {
        resolve(MenuBarInput(
            aggregate: .working, counts: AttentionCounts(working: 2, waiting: 0, unknown: 0), health: health, awake: awake,
            codex: codex, codex2: codex2, claude: claude, claude2: claude2, antigravity: antigravity, devin: devin,
            preferences: MenuBarPreferences(mode: mode, limits: Dictionary(uniqueKeysWithValues: limits.map { (MenuBarLimit(rawValue: $0)!, nil) })),
            now: now))
    }

    private let everyAccount = ["codex:fiveHour", "codex2:weekly", "claude:fiveHour", "claude2:fiveHour", "antigravity:bucket:gemini-argon-weekly"]

    @Test("One line per drawn item, left to right, with the awake state in the header; VoiceOver reads the same lines")
    func normalExample() {
        let p = make(codex: account(.codex, fiveHour: 9, weekly: 40), codex2: account(.codex2, fiveHour: 10, weekly: 93),
                     claude: account(.claude, fiveHour: 1, weekly: 30), claude2: account(.claude2, fiveHour: 4),
                     antigravity: argon(99.4), limits: everyAccount)
        let expected = [
            "Vigil · 2 working · keeping awake",
            "Codex 1 · 5h 9%",
            "Codex 2 · weekly 93%",
            "Claude · 5h 1%",
            "Claude 2 · 5h 4%",
            "Antigravity · Argon weekly 99%",
        ]
        #expect(p.tooltip == expected.joined(separator: "\n"))
        #expect(p.accessibilityValue == expected.joined(separator: ". "))
        // Limits not in the menu bar, ages of fresh readings and sources stay out.
        for absent in ["40%", "ago", "app-server", "banked", "@"] { #expect(!p.tooltip.contains(absent), "\(absent)") }
    }

    @Test("Awake header: keeping awake, nothing when not keeping, an assertion failure on its own line; T3 wording kept")
    func awakeHeader() {
        let codex = account(.codex, fiveHour: 9)
        #expect(make(codex: codex, limits: ["codex:fiveHour"], awake: .notKeeping).tooltip == "Vigil · 2 working\nCodex 1 · 5h 9%")
        #expect(make(codex: codex, limits: ["codex:fiveHour"], awake: nil).tooltip == "Vigil · 2 working\nCodex 1 · 5h 9%")
        let failed = make(codex: codex, limits: ["codex:fiveHour"], awake: .failed("Could not hold the Mac awake (IOKit error 5)"))
        #expect(failed.tooltip == "Vigil · 2 working\nCould not hold the Mac awake (IOKit error 5)\nCodex 1 · 5h 9%")
        #expect(make(codex: codex, limits: ["codex:fiveHour"], health: .notFound).tooltip.hasPrefix("Vigil · T3 not found · keeping awake\n"))
    }

    @Test("Problems only: a stale item says last known, age and reason; off-bar accounts appear only when failing or stale")
    func problems() {
        let p = make(codex: account(.codex, fiveHour: 9),
                     codex2: account(.codex2, weekly: 93, age: 18 * 60, failure: "Probe timed out"),
                     claude: account(.claude, fiveHour: 50),
                     claude2: account(.claude2, fiveHour: 20, weekly: 61, age: 25 * 60, stale: true),
                     antigravity: MenuBarAccountInput(account: .antigravity, availability: .present, failure: "Login required"),
                     limits: ["codex:fiveHour", "codex2:weekly"])
        #expect(p.tooltip == """
            Vigil · 2 working · keeping awake
            Codex 1 · 5h 9%
            Codex 2 · weekly last known 93% · 18m ago · Probe timed out
            Claude 2 · weekly last known 61% · 25m ago · stale
            Antigravity · unavailable · Login required
            """)
        // A fresh or still-reading account outside the menu bar gets no line.
        let quiet = make(codex: account(.codex, fiveHour: 9), claude: account(.claude, fiveHour: 50),
                         claude2: MenuBarAccountInput(account: .claude2, availability: .checking), limits: ["codex:fiveHour"])
        #expect(quiet.tooltip == "Vigil · 2 working · keeping awake\nCodex 1 · 5h 9%")
    }

    @Test("A retained window reads last known with its age even in a fresh account")
    func retainedWindow() {
        var codex = account(.codex, fiveHour: 80, age: 30)
        codex.windows.append(MenuBarWindowInput(kind: .weekly, window: window(40, age: 3_000, minutes: 10_080)))
        let p = make(codex: codex, limits: ["codex:weekly"])
        #expect(p.tooltip.hasSuffix("\nCodex 1 · weekly last known 40% · 50m ago · retained"))
    }

    @Test("Status mode says usage is off, then lists only account problems")
    func statusMode() {
        let p = make(codex: account(.codex, fiveHour: 9), codex2: account(.codex2, weekly: 93, stale: true),
                     claude: account(.claude, hasReading: false, failure: "Login required"),
                     limits: ["codex:fiveHour", "codex2:fiveHour"], mode: .status)
        #expect(p.slots.isEmpty)
        #expect(p.tooltip == """
            Vigil · 2 working · keeping awake
            Menu bar usage off (Status) · click for limits
            Codex 2 · weekly last known 93% · 1m ago · stale
            Claude · unavailable · Login required
            """)
    }

    @Test("Nothing drawn in Usage mode says so; a hidden item names its threshold and value")
    func nothingDrawn() {
        let codex = account(.codex, fiveHour: 12)
        let p = resolve(MenuBarInput(aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0), awake: .notKeeping,
                                     codex: codex, codex2: notSetUp(.codex2), claude: notSetUp(.claude),
                                     preferences: MenuBarPreferences(mode: .usage, limits: [MenuBarLimit(.codex, .window(.fiveHour)): nil], showUsage: .atLeast75),
                                     now: now))
        #expect(p.tooltip == "Vigil · All quiet\nNo limits in the menu bar · click for limits\nCodex 1 · 5h hidden below 75% (now 12%)")
    }

    @Test("Two accounts never print the same name: clashing nicknames fall back to menu bar names")
    func uniqueNames() {
        let limits = ["codex:fiveHour", "codex2:fiveHour", "claude:fiveHour", "claude2:fiveHour"]
        func lines(_ codexNick: String?, _ codex2Nick: String?, _ claudeNick: String?, _ claude2Nick: String?) -> [String] {
            make(codex: account(.codex, fiveHour: 1, nickname: codexNick), codex2: account(.codex2, fiveHour: 2, nickname: codex2Nick),
                 claude: account(.claude, fiveHour: 3, nickname: claudeNick), claude2: account(.claude2, fiveHour: 4, nickname: claude2Nick),
                 limits: limits).tooltip.split(separator: "\n").dropFirst().map { String($0.prefix { $0 != "·" } + "·") }
        }
        #expect(lines(nil, nil, nil, nil) == ["Codex 1 ·", "Codex 2 ·", "Claude ·", "Claude 2 ·"])
        // Distinct nicknames are used.
        #expect(make(codex: account(.codex, fiveHour: 1, nickname: "Home"), limits: ["codex:fiveHour"]).tooltip.hasSuffix("\nCodex · Home · 5h 1%"))
        // The same nickname twice, even in another case, uses the menu bar names.
        #expect(lines("Work", "work", nil, nil) == ["Codex 1 ·", "Codex 2 ·", "Claude ·", "Claude 2 ·"])
        // A nickname spelling another account's menu bar name gives way.
        #expect(lines("Codex 2", nil, nil, "Claude") == ["Codex 1 ·", "Codex 2 ·", "Claude ·", "Claude 2 ·"])
        let mixed = make(codex: account(.codex, fiveHour: 1, nickname: "Codex 2"), codex2: account(.codex2, fiveHour: 2),
                         claude: account(.claude, fiveHour: 3, nickname: "Home"), limits: limits).tooltip
        #expect(mixed.contains("\nCodex 1 · 5h 1%\nCodex 2 · 5h 2%\nClaude · Home · 5h 3%"), Comment(rawValue: mixed))
    }

    @Test("Highest used names itself, keeps its coverage note, and its placeholder claims no limit")
    func highestUsed() {
        var codex = account(.codex, fiveHour: 20, weekly: 71)
        codex.windows.append(MenuBarWindowInput(kind: .model("spark"), name: "Spark", window: window(.nan, minutes: 10_080)))
        #expect(make(codex: codex, limits: ["codex:highest"]).tooltip.hasSuffix("\nCodex 1 · highest: weekly 71% · coverage incomplete: Spark weekly invalid value"))
        #expect(make(codex: MenuBarAccountInput(account: .codex, availability: .checking), limits: ["codex:highest"]).tooltip.hasSuffix("\nCodex 1 · reading"))
        let failed = make(codex: account(.codex, hasReading: false, failure: "Login required"), limits: ["codex:highest"])
        #expect(failed.tooltip.hasSuffix("\nCodex 1 · unavailable · Login required"))
        #expect(!failed.tooltip.contains("5h"))
    }

    @Test("A selected 5h that isn't reported says weekly is not substituted; an unavailable item gives its reason")
    func missingAndUnavailable() {
        let p = make(codex2: account(.codex2, weekly: 90), limits: ["codex2:fiveHour"])
        #expect(p.tooltip.hasSuffix("\nNo limits in the menu bar · click for limits\nCodex 2 · 5h not reported (weekly not substituted)"))
        #expect(!p.tooltip.contains("90%"))
        let failed = make(codex: account(.codex, hasReading: false, failure: "Login required"), limits: ["codex:fiveHour"])
        #expect(failed.tooltip.hasSuffix("\nCodex 1 · 5h unavailable · Login required"))
        let missingBucket = make(antigravity: argon(50), limits: ["antigravity:bucket:gemini-5h"])
        #expect(missingBucket.tooltip.hasSuffix("\nAntigravity · Gemini (window unknown) unavailable · not reported"), Comment(rawValue: missingBucket.tooltip))
    }
}

extension MenuBarShortTooltipTests {
    private func devin(_ percent: Double?, age: TimeInterval = 60, stale: Bool = false, missingWindowReason: String? = nil) -> MenuBarAccountInput {
        MenuBarAccountInput(account: .devin, accountStale: stale, age: age, receivedAt: now.addingTimeInterval(-age),
                            windows: percent.map { [MenuBarWindowInput(kind: .weekly, window: window($0, age: age, minutes: 10_080))] } ?? [],
                            missingWindowReason: missingWindowReason)
    }

    @Test("The Devin weekly slot draws used %, dims when last known, and names Devin in the tooltip")
    func devinWeekly() throws {
        let fresh = make(devin: devin(13), limits: ["devin:weekly"])
        let slot = try #require(fresh.slots.first)
        #expect(fresh.slots.count == 1 && slot.identity == .window(.devin, .weekly) && slot.provider == .devin)
        #expect(slot.percent == 13 && slot.valueText == "13%" && !slot.degraded)
        #expect(fresh.tooltip == "Vigil · 2 working · keeping awake\nDevin · weekly 13% · 1m ago")

        let stale = make(devin: devin(13, age: 3 * 3_600, stale: true), limits: ["devin:weekly"])
        #expect(stale.slots.first?.degraded == true && stale.slots.first?.percent == 13)
        #expect(stale.tooltip == "Vigil · 2 working · keeping awake\nDevin · weekly last known 13% · 3h ago · stale")
    }

    @Test("After a reset since the reading, a selected Devin slot is hidden with its reset-since reason and no duplicate problem line")
    func devinSpent() {
        let reason = "weekly reset since last reading"
        for stale in [false, true] {
            let p = make(codex: account(.codex, fiveHour: 9), devin: devin(nil, age: stale ? 7_800 : 300, stale: stale, missingWindowReason: reason),
                         limits: ["codex:fiveHour", "devin:weekly"])
            #expect(!p.slots.contains { $0.provider == .devin })
            let age = stale ? "2h ago" : "5m ago"
            #expect(p.tooltip == "Vigil · 2 working · keeping awake\nCodex 1 · 5h 9%\nDevin · weekly reset since last reading · \(age)", Comment(rawValue: p.tooltip))
            for absent in ["not reported", "no usage reported", "unavailable"] { #expect(!p.tooltip.contains(absent), "\(absent)") }
        }
        // Without a reason a missing weekly window keeps the generic wording.
        var missing = devin(nil, age: 300)
        missing.failure = "Devin usage format not recognized"
        let generic = make(codex: account(.codex, fiveHour: 9), devin: missing, limits: ["codex:fiveHour", "devin:weekly"])
        #expect(generic.tooltip.hasSuffix("\nDevin · weekly not reported · 5m ago · Devin usage format not recognized"), Comment(rawValue: generic.tooltip))
    }
}
