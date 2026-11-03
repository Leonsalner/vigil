import Foundation
import VigilCLICore

/// LF1 rhythm arithmetic: recency-weighted usage rates by local weekday and time of day, shrunk
/// toward the identity mean, scaled by how this window compares with usual, integrated to reset.
/// Pure: every input is a value; times are epoch seconds and rates are percentage points per second.
enum QuotaForecast {
    static let halfLife = 28.0 * 86_400
    static let dailyHalfLife = 182.0 * 86_400
    static let dailyWeight = 0.1
    /// Daily rows only count when older than the detailed tier, so the two never overlap.
    static let detailedSpan = 182 * 86_400
    static let shrinkSeconds = 21_600.0
    static let scaleBounds = 0.25...4.0

    /// One eligible same-segment interval from an LH1 bin: uncapped, non-negative, short gaps.
    struct Interval: Equatable, Sendable {
        let from: Int
        let to: Int
        let delta: Double
        let segment: Int
        let offsetMinutes: Int
        /// Nil when the interval spans buckets or an offset change; it then teaches the mean only.
        let bucket: Int?
    }

    struct Rates: Equatable, Sendable {
        let weekly: Bool
        let mean: Double
        let buckets: [Double]

        func rate(local: Int) -> Double { buckets[QuotaForecast.bucket(local: local, weekly: weekly)] }
    }

    static func isWeekly(_ key: QuotaKey) -> Bool { key.durationMinutes > 300 }

    static func bucketCount(weekly: Bool) -> Int { weekly ? 42 : 168 }

    /// Weekday × six four-hour blocks (weekly/model) or weekday × hour (5h), in local time.
    static func bucket(local: Int, weekly: Bool) -> Int {
        let day = UsageDailyRollup.floorDiv(local, 86_400)
        let weekday = ((day + 4) % 7 + 7) % 7
        let hour = (local - day * 86_400) / 3_600
        return weekly ? weekday * 6 + hour / 4 : weekday * 24 + hour
    }

    /// Eligible intervals; `blocked` are times another co-reported limit of the account was capped.
    static func intervals(_ bins: [UsageHistory.Bin], key: QuotaKey, blocked: [ClosedRange<Int>] = []) -> [Interval] {
        let weekly = isWeekly(key)
        let limit = UsageDailyRollup.gapLimit(key)
        var result: [Interval] = []
        var previousOffset: Int?
        for bin in bins {
            defer { previousOffset = bin.offsetMinutes }
            guard let from = bin.deltaFrom, bin.covered > 0, !bin.flags.contains(.capped),
                  bin.delta >= 0, bin.largestGap <= limit,
                  !blocked.contains(where: { $0.overlaps(from...bin.lastAt) }) else { continue }
            let offset = bin.offsetMinutes * 60
            let sameOffset = previousOffset.map { $0 == bin.offsetMinutes } ?? true
            let first = bucket(local: from + offset, weekly: weekly)
            let attributable = sameOffset && first == bucket(local: bin.lastAt - 1 + offset, weekly: weekly)
            result.append(Interval(from: from, to: bin.lastAt, delta: bin.delta, segment: bin.segment,
                                   offsetMinutes: bin.offsetMinutes, bucket: attributable ? first : nil))
        }
        return result
    }

    /// Capped spans of an account's other limits; a flat interval under them is not low demand.
    static func cappedSpans(_ bins: [UsageHistory.Bin]) -> [ClosedRange<Int>] {
        var spans: [ClosedRange<Int>] = []
        for bin in bins where bin.flags.contains(.capped) {
            let span = (bin.deltaFrom ?? bin.firstAt)...bin.lastAt
            if let last = spans.last, span.lowerBound <= last.upperBound { spans[spans.count - 1] = last.lowerBound...max(last.upperBound, span.upperBound) }
            else { spans.append(span) }
        }
        return spans
    }

    /// Exponentially weighted sums, added chronologically. Stored relative to `base` so a later
    /// origin only rescales them: weight at `t` is `2^((at - t) / halfLife)`.
    struct Fit: Sendable {
        let weekly: Bool
        let base: Int
        private var delta: [Double]
        private var exposure: [Double]
        private var meanDelta = 0.0
        private var meanExposure = 0.0
        private var dayDelta = [Double](repeating: 0, count: 7)
        private var dayExposure = [Double](repeating: 0, count: 7)
        private(set) var days: Set<Int> = []

        init(weekly: Bool, base: Int) {
            self.weekly = weekly; self.base = base
            delta = Array(repeating: 0, count: QuotaForecast.bucketCount(weekly: weekly))
            exposure = delta
        }

        mutating func add(_ interval: Interval) {
            let weight = exp2(Double(interval.to - base) / QuotaForecast.halfLife)
            let seconds = Double(interval.to - interval.from)
            meanDelta += weight * interval.delta
            meanExposure += weight * seconds
            if let bucket = interval.bucket {
                delta[bucket] += weight * interval.delta
                exposure[bucket] += weight * seconds
            }
            days.insert(UsageDailyRollup.day(interval.to, offsetMinutes: interval.offsetMinutes))
        }

        /// A weak weekday prior from rows older than the detailed tier.
        mutating func add(_ row: UsageDailyRow) {
            guard row.usableExposure > 0 else { return }
            let weight = QuotaForecast.dailyWeight * exp2(Double(row.day * 86_400 - base) / QuotaForecast.dailyHalfLife)
            let weekday = ((row.day + 4) % 7 + 7) % 7
            dayDelta[weekday] += weight * row.usable
            dayExposure[weekday] += weight * Double(row.usableExposure)
            days.insert(row.day)
        }

        func rates(at time: Int) -> Rates? {
            let scale = exp2(-Double(time - base) / QuotaForecast.halfLife)
            let dailyScale = exp2(-Double(time - base) / QuotaForecast.dailyHalfLife)
            let allSeconds = meanExposure * scale + dayExposure.reduce(0, +) * dailyScale
            guard allSeconds > 0 else { return nil }
            let overall = (meanDelta * scale + dayDelta.reduce(0, +) * dailyScale) / allSeconds
            let weekdayMean = (0..<7).map { day in
                let seconds = meanExposure * scale + dayExposure[day] * dailyScale
                return seconds > 0 ? (meanDelta * scale + dayDelta[day] * dailyScale) / seconds : overall
            }
            let perDay = weekly ? 6 : 24
            let buckets = (0..<delta.count).map { index in
                let prior = weekdayMean[index / perDay]
                return (delta[index] * scale + prior * QuotaForecast.shrinkSeconds)
                    / (exposure[index] * scale + QuotaForecast.shrinkSeconds)
            }
            return Rates(weekly: weekly, mean: meanExposure > 0 ? meanDelta / meanExposure : overall, buckets: buckets)
        }
    }

    /// Expected change from `from` to `to`, stepping at local hour boundaries.
    static func integrate(_ rates: Rates, from: Int, to: Int, offsetMinutes: (Int) -> Int) -> Double {
        var time = from
        var sum = 0.0
        while time < to {
            let local = time + offsetMinutes(time) * 60
            let next = min(to, time + 3_600 - ((local % 3_600) + 3_600) % 3_600)
            sum += rates.rate(local: local) * Double(next - time)
            time = next
        }
        return sum
    }

    /// This window against usual over its clean observed intervals, shrunk toward 1.
    static func scale(_ rates: Rates, current: [Interval], weekly: Bool) -> Double {
        let clean = current.reduce(0) { $0 + $1.to - $1.from }
        guard clean >= (weekly ? 21_600 : 1_800) else { return 1 }
        let actual = current.reduce(0) { $0 + $1.delta }
        let expected = current.reduce(0.0) { sum, interval in
            sum + integrate(rates, from: interval.from, to: interval.to) { _ in interval.offsetMinutes }
        }
        let prior = rates.mean * shrinkSeconds
        guard expected + prior > 0 else { return 1 }
        return min(scaleBounds.upperBound, max(scaleBounds.lowerBound, (actual + prior) / (expected + prior)))
    }

    struct Projection: Equatable, Sendable {
        /// Uncapped; callers cap at 100 for display and scoring.
        let used: Double
        /// First time the projection reaches 100, rounded to the hour; nil if it does not.
        let runsOutAt: Int?
    }

    static func project(_ rates: Rates, scale: Double, used: Double, from: Int, to: Int,
                        offsetMinutes: (Int) -> Int) -> Projection {
        var time = from
        var total = used
        var crossing: Int?
        while time < to {
            let local = time + offsetMinutes(time) * 60
            let next = min(to, time + 3_600 - ((local % 3_600) + 3_600) % 3_600)
            let rate = rates.rate(local: local) * scale
            let step = rate * Double(next - time)
            if crossing == nil, total < 100, total + step >= 100, rate > 0 {
                let exact = time + Int(((100 - total) / rate).rounded(.up))
                crossing = (exact + 1_800) / 3_600 * 3_600
            }
            total += step
            time = next
        }
        return Projection(used: total, runsOutAt: crossing)
    }
}

/// What the popup and CLI show for one limit (LF1).
struct LearnedForecast: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case learning
        case ready(projectedUsed: Double, low: Double, high: Double, runsOutAt: Date?)
    }

    let state: State
    let observedAt: Date
    let targetAt: Date
    /// Distinct local days with eligible exposure.
    let historyDays: Int
    /// The used percent of the reading it was made for.
    var used: Double? = nil
}

extension LearnedForecast {
    /// The popup's one learned line.
    var text: String {
        switch state {
        case .learning:
            return "Learning · \(historyDays) day\(historyDays == 1 ? "" : "s")"
        case .ready(let used, let low, let high, let runsOutAt):
            if let runsOutAt { return "Likely runs out \(Self.weekday(runsOutAt)) ~\(Self.time(runsOutAt))" }
            return "Usually ends ~\(Int(used.rounded()))% · range \(Int(low.rounded()))–\(Int(high.rounded()))%"
        }
    }

    var help: String {
        let basis = "From your usual rhythm, observed \(UsageFormat.detail(observedAt)), to the reset at \(UsageFormat.detail(targetAt))"
        switch state {
        case .learning: return basis + ". Shown once it has beaten the projections above on earlier windows."
        case .ready: return basis + ". The range is the spread of earlier windows, not a guarantee."
        }
    }

    /// The CLI's `learnedForecast`.
    var info: LearnedForecastInfo {
        switch state {
        case .learning:
            return .init(state: .learning, observedAt: observedAt, targetAt: targetAt, historyDays: historyDays)
        case .ready(let used, let low, let high, let runsOutAt):
            return .init(state: .ready, observedAt: observedAt, targetAt: targetAt, historyDays: historyDays,
                         projectedUsedPercent: used, rangeLowPercent: low, rangeHighPercent: high, runsOutAt: runsOutAt)
        }
    }

    private static func weekday(_ date: Date) -> String { format(date, "EEE") }
    private static func time(_ date: Date) -> String { format(date, "HH:mm") }
    private static func format(_ date: Date, _ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
