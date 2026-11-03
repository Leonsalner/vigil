import Foundation
import Testing
@testable import Vigil

@Suite("Learned forecast replay")
struct QuotaForecastReplayTests {
    let utc = TimeZone(secondsFromGMT: 0)!

    func input(_ observations: [UsageHistory.Observation], rows: [UsageDailyRow] = [], key: QuotaKey = forecastWeekly,
               now: Int? = nil) -> QuotaForecastReplay.Input {
        QuotaForecastReplay.Input(key: key, bins: UsageHistory.bins(from: observations, size: 3_600), rows: rows,
                                  now: Date(timeIntervalSince1970: TimeInterval(now ?? (observations.last!.at + 60))), timeZone: utc)
    }

    func pair(_ actual: Double, learned: Double, average: Double?, recent: Double? = nil, target: Int = 0) -> QuotaForecastReplay.Pair {
        .init(origin: target - 3_600, target: target, actual: actual, learned: learned, average: average, recent: recent)
    }

    /// Sundays 10–20 alternate between 20 points and nothing; weekdays follow office hours.
    func alternatingSundays(_ local: Int) -> Double {
        let week = UsageDailyRollup.floorDiv(local - forecastMonday, 604_800)
        let day = UsageDailyRollup.floorDiv(local, 86_400)
        let hour = (local - day * 86_400) / 3_600
        if ((day + 4) % 7 + 7) % 7 == 0 { return week % 2 == 0 && (10..<20).contains(hour) ? 2 : 0 }
        return officeHours(local)
    }

    @Test("A real rhythm beats both PF1 baselines in every remaining-time group")
    func rhythmWins() throws {
        let outcome = QuotaForecastReplay.evaluate(input(weeklyObservations(weeks: 12, rate: officeHours)))
        for group in QuotaForecastReplay.Group.allCases {
            let result = try #require(outcome.groups[group])
            #expect(result.pairs.count >= 8 && result.passed)
            #expect(QuotaForecastReplay.meanError(result.pairs) { $0.learned }
                    < QuotaForecastReplay.meanError(result.pairs) { $0.average } * 0.9)
            // Targets are the last reading before reset; every method is scored there.
            #expect(result.pairs.allSatisfy { $0.actual == 70 && ($0.target - forecastMonday) % 604_800 == 167 * 3_600 })
        }
    }

    @Test("Steady use ties the window average, so the gate stays closed")
    func steadyTies() {
        let outcome = QuotaForecastReplay.evaluate(input(weeklyObservations(weeks: 12) { _ in 0.4 }))
        #expect(!outcome.groups.isEmpty && outcome.groups.values.allSatisfy { !$0.passed })
    }

    @Test("No future leakage: later bins and rows never change an earlier origin's scores")
    func noFutureLeakage() {
        let early = weeklyObservations(weeks: 10, rate: officeHours)
        let later = weeklyObservations(weeks: 4, start: forecastMonday + 10 * 604_800) { _ in 3 }
        var row = UsageDailyRow(day: (forecastMonday + 11 * 604_800) / 86_400, offsetMinutes: 0)
        row.usable = 90; row.usableExposure = 36_000
        let a = QuotaForecastReplay.evaluate(input(early, now: forecastMonday + 10 * 604_800))
        let b = QuotaForecastReplay.evaluate(input(early + later, rows: [row]))
        for group in QuotaForecastReplay.Group.allCases {
            let old = a.groups[group]?.pairs ?? []
            #expect(!old.isEmpty)
            #expect(Array((b.groups[group]?.pairs ?? []).prefix(old.count)) == old)
        }
    }

    @Test("Gate: needs ≥10% and ≥1 point lower MAE than each baseline with enough windows")
    func gate() {
        let win = (0..<8).map { _ in pair(50, learned: 51, average: 53) }
        #expect(QuotaForecastReplay.passes(win, weekly: true))
        #expect(!QuotaForecastReplay.passes(Array(win.prefix(7)), weekly: true))
        // Tie, 5% better, and 10.7% but only 0.6 points better all lose.
        #expect(!QuotaForecastReplay.passes((0..<8).map { _ in pair(50, learned: 52, average: 52) }, weekly: true))
        #expect(!QuotaForecastReplay.passes((0..<8).map { _ in pair(50, learned: 52, average: 52.1) }, weekly: true))
        #expect(!QuotaForecastReplay.passes((0..<8).map { _ in pair(50, learned: 55, average: 55.6) }, weekly: true))
        // Missing average labels do not count as wins.
        #expect(!QuotaForecastReplay.passes((0..<8).map { pair(50, learned: 51, average: $0 < 7 ? 53 : nil) }, weekly: true))
        // A recent baseline with enough pairs must also be beaten; with too few it is not compared.
        #expect(!QuotaForecastReplay.passes((0..<8).map { _ in pair(50, learned: 51, average: 53, recent: 51) }, weekly: true))
        #expect(QuotaForecastReplay.passes((0..<8).map { pair(50, learned: 51, average: 53, recent: $0 < 7 ? 50 : nil) }, weekly: true))
        // Short windows: ≥40 spanning ≥28 days.
        let short = (0..<40).map { pair(50, learned: 51, average: 53, target: $0 * 63_000) }
        #expect(short.last!.target >= 28 * 86_400 && QuotaForecastReplay.passes(short, weekly: false))
        #expect(!QuotaForecastReplay.passes(short.map { pair(50, learned: 51, average: 53, target: $0.target / 2) }, weekly: false))
        #expect(!QuotaForecastReplay.passes(Array(short.prefix(39)), weekly: false))
    }

    @Test("Groups are separate gates; the current reading's group decides learning or ready")
    func horizonIsolation() throws {
        #expect(QuotaForecastReplay.group(remaining: 3_599, key: forecastShort) == .near)
        #expect(QuotaForecastReplay.group(remaining: 3_600, key: forecastShort) == .middle)
        #expect(QuotaForecastReplay.group(remaining: 10_800, key: forecastShort) == .far)
        #expect(QuotaForecastReplay.group(remaining: 18_001, key: forecastShort) == nil)
        #expect(QuotaForecastReplay.group(remaining: 86_399, key: forecastWeekly) == .near)
        #expect(QuotaForecastReplay.group(remaining: 259_200, key: forecastWeekly) == .far)
        #expect(QuotaForecastReplay.group(remaining: 0, key: forecastWeekly) == nil)

        let history = weeklyObservations(weeks: 12, rate: alternatingSundays)
        let outcome = QuotaForecastReplay.evaluate(input(history))
        #expect(outcome.groups[.far]?.passed == true && outcome.groups[.near]?.passed == false)
        let next = weeklyObservations(weeks: 13, rate: alternatingSundays).suffix(168)
        // Monday 11:30, far from reset: ready with a bounded range.
        let monday = try #require(QuotaForecastReplay.forecast(input(history + next.prefix(12))))
        guard case .ready(let point, let low, let high, let runsOut) = monday.state else { Issue.record("not ready"); return }
        let used = next[next.startIndex + 11].used
        #expect(used <= low && low <= point && point <= high && high <= 100 && runsOut == nil)
        #expect(point > 70 && point < 90)
        #expect(monday.targetAt.timeIntervalSince1970 == TimeInterval(forecastMonday + 13 * 604_800))
        #expect(monday.observedAt.timeIntervalSince1970 == TimeInterval(next[next.startIndex + 11].at))
        // Sunday, under a day left: that group never passed, so it is still learning.
        let sunday = try #require(QuotaForecastReplay.forecast(input(history + next.prefix(150))))
        #expect(sunday.state == .learning && sunday.historyDays == 13 * 7)
    }

    @Test("Labels and abstention: gaps, broken starts, held and rounded caps")
    func labels() {
        let base = weeklyObservations(weeks: 2) { _ in 0.4 }
        // A window whose readings stop a day before reset gets no label.
        let gap = Array(base.prefix(168 + 140))
        #expect(QuotaForecastReplay.evaluate(input(gap, now: forecastMonday + 3 * 604_800)).unlabelled == 1)
        // A window that began broken is invalidated, as PF1 shows it.
        let broken = base.enumerated().map { index, o in
            index == 168 ? UsageHistory.Observation(at: o.at, used: o.used, resetsAt: o.resetsAt, offsetMinutes: 0, segment: o.segment, boundary: .broken) : o
        }
        #expect(QuotaForecastReplay.evaluate(input(broken, now: forecastMonday + 2 * 604_800)).unlabelled == 1)
        // A cap that held to the end labels 100; one that fell back (a rounded 100) abstains.
        let held = weeklyObservations(weeks: 2) { _ in 1 }
        let heldOutcome = QuotaForecastReplay.evaluate(input(held))
        #expect(heldOutcome.unlabelled == 0 && heldOutcome.groups[.far]?.pairs.allSatisfy { $0.actual == 100 } == true)
        let fell = held.enumerated().map { index, o in
            index == 167 ? UsageHistory.Observation(at: o.at, used: 99.6, resetsAt: o.resetsAt, offsetMinutes: 0, segment: o.segment, boundary: .continued) : o
        }
        #expect(QuotaForecastReplay.evaluate(input(fell)).unlabelled == 1)
        // The first window has no earlier evidence at its first origin: it abstains, not wins.
        let first = QuotaForecastReplay.evaluate(input(weeklyObservations(weeks: 1, rate: officeHours)))
        #expect(first.groups.values.allSatisfy { !$0.passed })
    }

    @Test("Suppressed for a reached cap, a broken window or no reset; learning without history")
    func suppression() throws {
        let history = weeklyObservations(weeks: 1, rate: officeHours)
        let current = Array(history.prefix(20))
        let learning = try #require(QuotaForecastReplay.forecast(input(current)))
        #expect(learning.state == .learning && learning.historyDays == 1)
        var capped = current
        let last = capped.removeLast()
        capped.append(.init(at: last.at, used: 100, resetsAt: last.resetsAt, offsetMinutes: 0, segment: last.segment, boundary: .continued))
        #expect(QuotaForecastReplay.forecast(input(capped)) == nil)
        let noReset = current.map { UsageHistory.Observation(at: $0.at, used: $0.used, resetsAt: nil, offsetMinutes: 0, segment: $0.segment, boundary: $0.boundary) }
        #expect(QuotaForecastReplay.forecast(input(noReset)) == nil)
        let broken = current.enumerated().map { index, o in
            UsageHistory.Observation(at: o.at, used: o.used, resetsAt: o.resetsAt, offsetMinutes: 0, segment: o.segment, boundary: index == 0 ? .broken : o.boundary)
        }
        #expect(QuotaForecastReplay.forecast(input(broken)) == nil)
    }

    @Test("Weighted range quantiles favour recent windows")
    func quantiles() {
        let values: [(value: Double, weight: Double)] = [(-10, 0.1), (0, 1), (2, 1), (5, 1), (20, 0.1)]
        #expect(QuotaForecastReplay.quantile(values, 0.1) == 0)
        #expect(QuotaForecastReplay.quantile(values, 0.9) == 5)
        #expect(QuotaForecastReplay.quantile([], 0.5) == nil)
    }
}
