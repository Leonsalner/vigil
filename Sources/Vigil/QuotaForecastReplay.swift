import Foundation

/// LF1 self-check: a chronological rolling-origin replay over LH1 bins scores the rhythm estimate
/// against both PF1 baselines at identical origin/target pairs. Each origin sees only bins whose
/// last endpoint is not after it, and daily rows older than the detailed tier.
enum QuotaForecastReplay {
    /// Remaining time at the origin: 5h `0–1h`, `1–3h`, `3–5h`; weekly/model `0–24h`, `24–72h`, `72h–reset`.
    enum Group: Int, CaseIterable, Sendable { case near, middle, far }

    static func group(remaining: Int, key: QuotaKey) -> Group? {
        let duration = key.durationMinutes * 60
        guard remaining > 0, remaining <= duration else { return nil }
        let (near, middle) = QuotaForecast.isWeekly(key) ? (86_400, 259_200) : (3_600, 10_800)
        return remaining < near ? .near : remaining < middle ? .middle : .far
    }

    struct Pair: Equatable, Sendable {
        let origin: Int
        let target: Int
        let actual: Double
        let learned: Double
        let average: Double?
        let recent: Double?
    }

    struct GroupResult: Equatable, Sendable {
        var pairs: [Pair] = []
        /// Origins (first in group with a valid PF1 average) the estimate could not score yet.
        var abstained = 0
        var passed = false
    }

    struct Outcome: Sendable {
        var groups: [Group: GroupResult] = [:]
        /// Windows that ended without a usable label.
        var unlabelled = 0
        var fit: QuotaForecast.Fit
        var intervals: [QuotaForecast.Interval]
    }

    struct Input: Sendable {
        let key: QuotaKey
        let bins: [UsageHistory.Bin]
        let rows: [UsageDailyRow]
        var blocked: [ClosedRange<Int>] = []
        let now: Date
        let timeZone: TimeZone
    }

    static let minimumWeekly = 8
    static let minimumShort = 40
    static let minimumShortSpan = 28 * 86_400

    private struct Origin {
        let at: Int
        let bin: Int
        let segmentStart: Int
        let group: Group
        let target: Int
        let actual: Double
        let reset: Int
    }

    static func evaluate(_ input: Input) -> Outcome {
        let key = input.key, bins = input.bins
        let now = Int(input.now.timeIntervalSince1970)
        let weekly = QuotaForecast.isWeekly(key)
        let duration = key.durationMinutes * 60
        let tolerance = weekly ? 3_600 : 900
        let intervals = QuotaForecast.intervals(bins, key: key, blocked: input.blocked)
        var outcome = Outcome(fit: QuotaForecast.Fit(weekly: weekly, base: bins.first?.firstAt ?? now), intervals: intervals)

        var origins: [Origin] = []
        var start = 0
        while start < bins.count {
            let segment = bins[start].segment
            let end = bins[start...].firstIndex { $0.segment != segment } ?? bins.count
            defer { start = end }
            let last = bins[end - 1]
            guard let reset = last.resetsAt, reset <= now else { continue }
            guard !bins[start].flags.contains(.broken), last.lastAt <= reset, reset - last.lastAt <= tolerance,
                  let actual = label(bins[start..<end]) else { outcome.unlabelled += 1; continue }
            for group in Group.allCases {
                if let index = (start..<end).first(where: {
                    bins[$0].lastAt < last.lastAt && bins[$0].lastUsed < 100
                        && Self.group(remaining: reset - bins[$0].lastAt, key: key) == group
                        && QuotaPace.averageRate(used: bins[$0].lastUsed, elapsed: Double(bins[$0].lastAt - reset + duration),
                                                 duration: Double(duration)) != nil
                }) {
                    origins.append(Origin(at: bins[index].lastAt, bin: index, segmentStart: start, group: group,
                                          target: last.lastAt, actual: actual, reset: reset))
                }
            }
        }
        origins.sort { $0.at < $1.at }

        var fit = outcome.fit
        var added = 0
        var rowIndex = 0
        var bySegment: [Int: [QuotaForecast.Interval]] = [:]
        let rows = input.rows.sorted { $0.day < $1.day }
        func advance(to time: Int) {
            while added < intervals.count, intervals[added].to <= time {
                fit.add(intervals[added])
                bySegment[intervals[added].segment, default: []].append(intervals[added])
                added += 1
            }
            while rowIndex < rows.count, (rows[rowIndex].day + 1) * 86_400 <= time - QuotaForecast.detailedSpan {
                fit.add(rows[rowIndex]); rowIndex += 1
            }
        }
        for origin in origins {
            advance(to: origin.at)
            var result = outcome.groups[origin.group] ?? GroupResult()
            let bin = bins[origin.bin]
            let elapsed = Double(origin.at - (origin.reset - duration))
            guard let rates = fit.rates(at: origin.at),
                  let averageRate = QuotaPace.averageRate(used: bin.lastUsed, elapsed: elapsed, duration: Double(duration)) else {
                result.abstained += 1
                outcome.groups[origin.group] = result
                continue
            }
            let left = Double(origin.target - origin.at)
            let scale = QuotaForecast.scale(rates, current: bySegment[bin.segment] ?? [], weekly: weekly)
            let learned = QuotaForecast.project(rates, scale: scale, used: bin.lastUsed, from: origin.at, to: origin.target) { _ in bin.offsetMinutes }
            let horizon = QuotaPace.horizon(minutes: key.durationMinutes)
            var samples: [QuotaPace.Measurement] = []
            for item in bins[origin.segmentStart...origin.bin] {
                for (at, used) in [(item.firstAt, item.firstUsed), (item.lastAt, item.lastUsed)]
                where Double(at) >= Double(origin.at) - horizon && samples.last.map({ $0.at.timeIntervalSince1970 < Double(at) }) ?? true {
                    samples.append(.init(used: used, at: Date(timeIntervalSince1970: TimeInterval(at))))
                }
            }
            let recentRate = QuotaPace.recentRate(samples, horizon: horizon)
            result.pairs.append(Pair(
                origin: origin.at, target: origin.target, actual: origin.actual,
                learned: min(100, learned.used),
                average: min(100, bin.lastUsed + averageRate * left),
                recent: recentRate.map { min(100, bin.lastUsed + $0 * left) }
            ))
            outcome.groups[origin.group] = result
        }
        for (group, result) in outcome.groups {
            outcome.groups[group]?.passed = passes(result.pairs, weekly: weekly)
        }
        advance(to: max(now, bins.last?.lastAt ?? now))
        outcome.fit = fit
        return outcome
    }

    /// Realized use at the last reading near reset: uncapped, or 100 when the cap held to the end.
    private static func label(_ bins: ArraySlice<UsageHistory.Bin>) -> Double? {
        guard let capped = bins.firstIndex(where: { $0.flags.contains(.capped) }) else { return bins.last!.lastUsed }
        let held = bins[capped].lastUsed >= 100 && bins[(capped + 1)...].allSatisfy { $0.firstUsed >= 100 && $0.lastUsed >= 100 }
        return held ? 100 : nil
    }

    static func meanError(_ pairs: [Pair], _ prediction: (Pair) -> Double?) -> Double {
        pairs.reduce(0) { $0 + abs((prediction($1) ?? 0) - $1.actual) } / Double(max(1, pairs.count))
    }

    /// ≥10% and ≥1 point lower remaining-% MAE than each baseline with adequate pairs.
    static func passes(_ pairs: [Pair], weekly: Bool) -> Bool {
        func adequate(_ pairs: [Pair]) -> Bool {
            if weekly { return pairs.count >= minimumWeekly }
            guard pairs.count >= minimumShort, let first = pairs.map(\.target).min(), let last = pairs.map(\.target).max() else { return false }
            return last - first >= minimumShortSpan
        }
        func beats(_ pairs: [Pair], _ baseline: (Pair) -> Double?) -> Bool {
            let learned = meanError(pairs) { $0.learned }
            let other = meanError(pairs, baseline)
            return learned <= other * 0.9 && learned <= other - 1
        }
        let average = pairs.filter { $0.average != nil }
        guard adequate(average), beats(average, { $0.average }) else { return false }
        let recent = pairs.filter { $0.recent != nil }
        return !adequate(recent) || beats(recent, { $0.recent })
    }

    /// Weighted quantile; recent windows count more, each window once.
    static func quantile(_ values: [(value: Double, weight: Double)], _ q: Double) -> Double? {
        let sorted = values.sorted { $0.value < $1.value }
        let total = sorted.reduce(0) { $0 + $1.weight }
        guard total > 0 else { return nil }
        var sum = 0.0
        for item in sorted {
            sum += item.weight
            if sum >= q * total { return item.value }
        }
        return sorted.last?.value
    }

    /// The learned result for the latest reading, or nil when it must stay hidden.
    static func forecast(_ input: Input) -> LearnedForecast? {
        guard let last = input.bins.last, let reset = last.resetsAt else { return nil }
        let key = input.key
        let segmentStart = input.bins.lastIndex { $0.segment != last.segment }.map { $0 + 1 } ?? 0
        guard last.lastUsed < 100, Double(reset) > input.now.timeIntervalSince1970,
              !input.bins[segmentStart].flags.contains(.broken),
              let group = group(remaining: reset - last.lastAt, key: key) else { return nil }
        let outcome = evaluate(input)
        let observedAt = Date(timeIntervalSince1970: TimeInterval(last.lastAt))
        let targetAt = Date(timeIntervalSince1970: TimeInterval(reset))
        let days = outcome.fit.days.count
        let learning = LearnedForecast(state: .learning, observedAt: observedAt, targetAt: targetAt, historyDays: days,
                                       used: last.lastUsed)
        guard let result = outcome.groups[group], result.passed, let rates = outcome.fit.rates(at: last.lastAt) else { return learning }
        let now = input.now.timeIntervalSince1970
        let residuals = result.pairs.map { (value: $0.actual - $0.learned, weight: exp2(-(now - Double($0.target)) / QuotaForecast.halfLife)) }
        guard let low = quantile(residuals, 0.1), let high = quantile(residuals, 0.9) else { return learning }
        let current = outcome.intervals.filter { $0.segment == last.segment }
        let scale = QuotaForecast.scale(rates, current: current, weekly: QuotaForecast.isWeekly(key))
        let projection = QuotaForecast.project(rates, scale: scale, used: last.lastUsed, from: last.lastAt, to: reset) {
            input.timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval($0))) / 60
        }
        let point = min(100, projection.used)
        let bound = { (value: Double) in min(100, max(last.lastUsed, value)) }
        return LearnedForecast(
            state: .ready(projectedUsed: point, low: bound(point + low), high: bound(point + high),
                          runsOutAt: projection.runsOutAt.map { Date(timeIntervalSince1970: TimeInterval(min($0, reset))) }),
            observedAt: observedAt, targetAt: targetAt, historyDays: days, used: last.lastUsed
        )
    }
}

/// Caches LF1 results per stream in memory, recomputed off the main actor after each accepted
/// probe batch for the streams it changed. Deletion and account replacement void older results.
@MainActor
final class QuotaForecaster: ObservableObject {
    @Published var results: [QuotaKey: LearnedForecast] = [:]
    let usage: UsageHistory
    private let now: @Sendable () -> Date
    let timeZone: TimeZone
    private var generation: Int
    private var pending: Set<QuotaKey>
    private var task: Task<Void, Never>?

    init(usage: UsageHistory, now: @escaping @Sendable () -> Date = Date.init, timeZone: TimeZone = .autoupdatingCurrent) {
        self.usage = usage
        self.now = now
        self.timeZone = timeZone
        generation = usage.generation
        pending = usage.keys
        _ = usage.takeChanged()
        schedule()
    }

    func forecast(for key: QuotaKey) -> LearnedForecast? {
        guard usage.isEnabled, generation == usage.generation else { return nil }
        return results[key]
    }

    /// The result for this reading: the same used percent and reset (within `resetSlack`, since
    /// Claude's reset times jitter by a second), observed at or up to `maxAge` after the recorded
    /// reading. That covers readings history skipped (under a minute apart, or the cached one
    /// shown after a relaunch). Older or different readings show nothing.
    func forecast(for key: QuotaKey, window: UsageWindow) -> LearnedForecast? {
        guard let result = forecast(for: key), let reset = window.resetsAt else { return nil }
        let age = Int(window.observedAt.timeIntervalSince1970.rounded(.down)) - Int(result.observedAt.timeIntervalSince1970)
        guard age >= 0, Double(age) <= UsageHistory.maxAge,
              abs(reset.timeIntervalSince(result.targetAt)) <= Self.resetSlack,
              result.used.map({ $0 == window.usedPercent }) ?? (age == 0) else { return nil }
        return result
    }

    static let resetSlack: TimeInterval = 60

    /// After a committed batch.
    func update() {
        if generation != usage.generation {
            generation = usage.generation
            results = [:]
            pending = usage.keys
            _ = usage.takeChanged()
        } else {
            pending.formUnion(usage.takeChanged())
        }
        schedule()
    }

    /// A user-cleared slot must not discard other providers' ready forecasts.
    func clear(provider: String, slot: String) {
        generation = usage.generation
        results = results.filter { $0.key.provider != provider || $0.key.slot != slot }
        pending = usage.keys
        _ = usage.takeChanged()
        schedule()
    }

    /// Waits for in-flight work; for tests.
    func settle() async {
        while let task { await task.value }
    }

    private func schedule() {
        guard task == nil, usage.isEnabled, !pending.isEmpty else { return }
        let date = now()
        let inputs = pending.map { key in
            let blocked = usage.keys.filter { $0 != key && $0.provider == key.provider && $0.slot == key.slot }
                .flatMap { QuotaForecast.cappedSpans(usage.bins(for: $0)) }
            return QuotaForecastReplay.Input(key: key, bins: usage.bins(for: key), rows: usage.dailyRows(for: key),
                                             blocked: blocked, now: date, timeZone: timeZone)
        }
        pending = []
        let generation = generation
        task = Task { [weak self] in
            let computed = await Task.detached(priority: .utility) {
                inputs.map { ($0.key, QuotaForecastReplay.forecast($0)) }
            }.value
            guard let self else { return }
            self.task = nil
            if generation == self.usage.generation, generation == self.generation {
                for (key, value) in computed { self.results[key] = value }
            }
            self.schedule()
        }
    }
}
