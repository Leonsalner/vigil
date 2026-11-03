import Foundation
import Testing
@testable import Vigil

/// Monday 2027-01-18 00:00 UTC; weekday index 1 in LF1's Sunday-first buckets.
let forecastMonday = 20_836 * 86_400
let forecastWeekly = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 10_080)
let forecastShort = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)

/// Back-to-back weekly windows from `start`, readings on the hour, `rate(t)` points per hour at local time `t`.
func weeklyObservations(weeks: Int, start: Int = forecastMonday, offsetMinutes: Int = 0,
                        rate: (Int) -> Double) -> [UsageHistory.Observation] {
    var result: [UsageHistory.Observation] = []
    for week in 0..<weeks {
        let segment = start + week * 604_800
        var used = 0.0
        for hour in 0..<168 {
            let at = segment + hour * 3_600
            if hour > 0 { used = min(100, used + rate(at - 3_600 + offsetMinutes * 60)) }
            result.append(.init(at: at, used: used, resetsAt: segment + 604_800, offsetMinutes: offsetMinutes,
                                segment: segment, boundary: hour > 0 ? .continued : (week == 0 ? .start : .reset)))
        }
    }
    return result
}

/// Weekdays 09–17 local, 1.75 points per hour (70% a week); nothing at weekends.
func officeHours(_ local: Int) -> Double {
    let day = UsageDailyRollup.floorDiv(local, 86_400)
    let weekday = ((day + 4) % 7 + 7) % 7
    let hour = (local - day * 86_400) / 3_600
    return (1...5).contains(weekday) && (9..<17).contains(hour) ? 1.75 : 0
}

func interval(_ from: Int, _ to: Int, _ delta: Double, segment: Int = 0, weekly: Bool = true) -> QuotaForecast.Interval {
    QuotaForecast.Interval(from: from, to: to, delta: delta, segment: segment, offsetMinutes: 0,
                           bucket: QuotaForecast.bucket(local: from, weekly: weekly))
}

@Suite("Learned forecast arithmetic")
struct QuotaForecastTests {
    let utc = TimeZone(secondsFromGMT: 0)!

    func fitRates(_ bins: [UsageHistory.Bin], at: Int, key: QuotaKey = forecastWeekly) -> QuotaForecast.Rates? {
        var fit = QuotaForecast.Fit(weekly: QuotaForecast.isWeekly(key), base: bins.first?.firstAt ?? at)
        for interval in QuotaForecast.intervals(bins, key: key) { fit.add(interval) }
        return fit.rates(at: at)
    }

    @Test("A known weekday/office-hours rhythm is learned per four-hour block")
    func knownRhythm() throws {
        let bins = UsageHistory.bins(from: weeklyObservations(weeks: 6, rate: officeHours), size: 3_600)
        let rates = try #require(fitRates(bins, at: forecastMonday + 6 * 604_800))
        let mondayMorning = rates.rate(local: forecastMonday + 7 * 86_400 + 9 * 3_600 + 60) * 3_600
        let mondayNight = rates.rate(local: forecastMonday + 7 * 86_400 + 2 * 3_600) * 3_600
        let saturdayNoon = rates.rate(local: forecastMonday + 5 * 86_400 + 12 * 3_600) * 3_600
        #expect(mondayMorning > 0.8 && mondayMorning < 1.75)
        #expect(mondayNight < 0.2 && saturdayNoon < 0.2)
        // Integrating a whole usual week gives about the usual weekly total.
        let week = QuotaForecast.integrate(rates, from: forecastMonday, to: forecastMonday + 604_800) { _ in 0 }
        #expect(abs(week - 70) < 4)
    }

    @Test("Recency: a 28-day half-life follows a changed rhythm")
    func recencyDecay() throws {
        // Twelve weeks of nights only, then six weeks of office hours.
        let nights: (Int) -> Double = { local in (local % 86_400) / 3_600 < 4 ? 1 : 0 }
        let old = weeklyObservations(weeks: 12, rate: nights)
        let new = weeklyObservations(weeks: 6, start: forecastMonday + 12 * 604_800, rate: officeHours)
        let bins = UsageHistory.bins(from: old + new, size: 3_600)
        let rates = try #require(fitRates(bins, at: forecastMonday + 18 * 604_800))
        let day = forecastMonday + 18 * 604_800 + 86_400
        #expect(rates.rate(local: day + 10 * 3_600) > rates.rate(local: day + 3_600))
    }

    @Test("A sparse bucket is shrunk toward the identity mean with six hours of exposure")
    func sparseShrinkage() throws {
        var fit = QuotaForecast.Fit(weekly: true, base: forecastMonday)
        // A long quiet history, then one 30-minute burst of 10 points.
        for hour in 0..<48 { fit.add(interval(forecastMonday + hour * 3_600, forecastMonday + hour * 3_600 + 3_600, 0.1)) }
        let burst = forecastMonday + 50 * 3_600
        fit.add(interval(burst, burst + 1_800, 10))
        let rates = try #require(fit.rates(at: burst + 1_800))
        let raw = 10.0 / 1_800
        let shrunk = rates.rate(local: burst)
        #expect(shrunk < raw / 5 && shrunk > rates.mean)
        // Six hours of mean-equivalent exposure: (10 + mean·6h) / (1800 + 6h), all weights ≈1.
        let expected = (10 + rates.mean * 21_600) / (1_800 + 21_600)
        #expect(abs(shrunk - expected) / expected < 0.01)
    }

    @Test("Old daily rows give a weak weekday prior only")
    func dailyPrior() throws {
        var fit = QuotaForecast.Fit(weekly: true, base: forecastMonday)
        var saturday = UsageDailyRow(day: forecastMonday / 86_400 - 191, offsetMinutes: 0)
        #expect(((saturday.day + 4) % 7) == 6)
        saturday.usable = 50; saturday.usableExposure = 36_000
        fit.add(saturday)
        // Daily rows alone give a weekday mean; no time-of-day pattern is invented.
        let alone = try #require(fit.rates(at: forecastMonday))
        let sat = forecastMonday + 5 * 86_400
        #expect(alone.rate(local: sat + 3_600) == alone.rate(local: sat + 20 * 3_600))
        for hour in 0..<(7 * 24) { fit.add(interval(forecastMonday + hour * 3_600, forecastMonday + hour * 3_600 + 3_600, 0.1)) }
        let rates = try #require(fit.rates(at: forecastMonday + 7 * 86_400))
        // Detailed observations dominate: the 0.1-weighted old Saturday nudges the prior only slightly.
        #expect(rates.rate(local: sat + 3_600) * 3_600 < 0.2)
        #expect(rates.rate(local: sat + 3_600) > rates.rate(local: forecastMonday + 2 * 86_400 + 3_600))
    }

    @Test("Censoring: caps, negative changes, long gaps, blocked spans and cross-bucket intervals")
    func censoring() {
        func bin(_ at: Int, from: Int, delta: Double, gap: Int = 3_600, flags: UsageHistory.Flags = []) -> UsageHistory.Bin {
            var bin = UsageHistory.Bin(start: at - at % 3_600, first: .init(at: at, used: 50, resetsAt: nil, offsetMinutes: 0, segment: 1, boundary: .continued))
            bin.deltaFrom = from; bin.delta = delta; bin.covered = at - from; bin.largestGap = gap; bin.flags = flags; bin.count = 1
            return bin
        }
        let t = forecastMonday + 3_600
        let bins = [
            bin(t + 1_800, from: t, delta: 1),                                // ok
            bin(t + 3_600 + 1_800, from: t + 3_600, delta: 0, flags: .capped),   // flat capped plateau
            bin(t + 7_200 + 1_800, from: t + 7_200, delta: -1),               // drop
            bin(t + 4 * 3_600, from: t + 3 * 3_600, delta: 1, gap: 7_201),    // gap
            bin(t + 6 * 3_600, from: t + 5 * 3_600, delta: 1),                // blocked by another cap
            bin(t + 8 * 3_600, from: t + 6 * 3_600 + 1_800, delta: 2, gap: 5_400), // crosses a block: mean only
        ]
        let found = QuotaForecast.intervals(bins, key: forecastWeekly, blocked: [(t + 5 * 3_600 + 60)...(t + 5 * 3_600 + 120)])
        #expect(found.map(\.to) == [t + 1_800, t + 8 * 3_600])
        #expect(found[0].bucket != nil && found[1].bucket == nil)
        // A 5h stream allows only 30-minute gaps.
        #expect(QuotaForecast.intervals([bins[0]], key: forecastShort).isEmpty)
        // Spans of another limit's caps merge.
        var capped = bins[1]; capped.lastAt = t + 9_000
        #expect(QuotaForecast.cappedSpans([bins[1], capped]) == [(t + 3_600)...(t + 9_000)])
    }

    @Test("Scale: shrunk, clamped to 0.25–4, 1 before enough exposure or with zero usual use")
    func scaleBounds() {
        let flat = QuotaForecast.Rates(weekly: true, mean: 1.0 / 3_600, buckets: Array(repeating: 1.0 / 3_600, count: 42))
        let hours = (0..<6).map { interval(forecastMonday + $0 * 3_600, forecastMonday + $0 * 3_600 + 3_600, 50) }
        #expect(QuotaForecast.scale(flat, current: hours, weekly: true) == 4)
        let quiet = hours.map { interval($0.from, $0.to, 0) }
        #expect(QuotaForecast.scale(flat, current: quiet, weekly: true) == 0.5)
        #expect(QuotaForecast.scale(flat, current: Array(hours.prefix(5)), weekly: true) == 1)
        let zero = QuotaForecast.Rates(weekly: true, mean: 0, buckets: Array(repeating: 0, count: 42))
        #expect(QuotaForecast.scale(zero, current: hours, weekly: true) == 1)
        let normal = hours.map { interval($0.from, $0.to, 1) }
        #expect(abs(QuotaForecast.scale(flat, current: normal, weekly: true) - 1) < 1e-9)
    }

    @Test("DST/travel: integration counts actual elapsed seconds and uses each instant's offset")
    func dst() {
        var buckets = Array(repeating: 0.0, count: 168)
        for day in 0..<7 { buckets[day * 24 + 9] = 1.0 / 3_600 }  // 09:00–10:00 local
        let rates = QuotaForecast.Rates(weekly: false, mean: 0, buckets: buckets)
        let start = forecastMonday
        // UTC, then +02:00 from noon: 09:00 local the next day is 07:00 UTC.
        let offset: (Int) -> Int = { $0 < start + 12 * 3_600 ? 0 : 120 }
        #expect(QuotaForecast.integrate(rates, from: start, to: start + 86_400 + 7 * 3_600, offsetMinutes: offset) == 1)
        #expect(QuotaForecast.integrate(rates, from: start, to: start + 86_400 + 7 * 3_600) { _ in 0 } == 1)
        // A half-hour offset still steps at local hour boundaries.
        #expect(abs(QuotaForecast.integrate(rates, from: start, to: start + 86_400) { _ in 30 } - 1) < 1e-9)
    }

    @Test("Projection: first crossing rounded to the hour, never past the target")
    func projection() {
        let rates = QuotaForecast.Rates(weekly: true, mean: 10.0 / 3_600, buckets: Array(repeating: 10.0 / 3_600, count: 42))
        let result = QuotaForecast.project(rates, scale: 1, used: 75, from: forecastMonday, to: forecastMonday + 5 * 3_600) { _ in 0 }
        #expect(abs(result.used - 125) < 1e-9 && result.runsOutAt == forecastMonday + 3 * 3_600)
        let short = QuotaForecast.project(rates, scale: 1, used: 75, from: forecastMonday, to: forecastMonday + 3_600) { _ in 0 }
        #expect(abs(short.used - 85) < 1e-9 && short.runsOutAt == nil)
    }

    @Test("No eligible exposure means no rates")
    func empty() {
        #expect(QuotaForecast.Fit(weekly: true, base: 0).rates(at: 0) == nil)
    }
}
