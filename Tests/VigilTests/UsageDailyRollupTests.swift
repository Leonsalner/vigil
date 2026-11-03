import Foundation
import Testing
@testable import Vigil

@MainActor
@Suite("Usage daily rollup")
struct UsageDailyRollupTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-daily-\(UUID().uuidString)")
    let utc = TimeZone(secondsFromGMT: 0)!
    let key = forecastWeekly
    let other = QuotaKey(provider: "claude", slot: "claude", durationMinutes: 10_080)

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time = forecastMonday
        func now() -> Date { lock.withLock { Date(timeIntervalSince1970: TimeInterval(time)) } }
        func set(_ value: Int) { lock.withLock { time = value } }
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }

    func history(_ clock: Clock) -> UsageHistory { UsageHistory(directory: directory, now: clock.now, timeZone: utc) }

    /// Hourly readings from `from` for `hours`, one point per hour, into a weekly window resetting at `reset`.
    func record(_ usage: UsageHistory, _ clock: Clock, from: Int, hours: Int, startUsed: Double = 0,
                key: QuotaKey? = nil, reset: Int = forecastMonday + 604_800) {
        for hour in 0..<hours {
            let at = from + hour * 3_600
            clock.set(at)
            let window = UsageWindow(durationMinutes: 10_080, usedPercent: startUsed + Double(hour),
                                     resetsAt: Date(timeIntervalSince1970: TimeInterval(reset)),
                                     observedAt: Date(timeIntervalSince1970: TimeInterval(at)))
            usage.add(window, for: key ?? self.key, boundary: .continued)
            usage.commit()
        }
    }

    @Test("Completed days fold once; refolding and restart never add a day twice")
    func idempotentFold() throws {
        defer { cleanup() }
        let clock = Clock()
        let usage = history(clock)
        record(usage, clock, from: forecastMonday + 3_600, hours: 47)  // Mon 01:00 – Tue 23:00
        // Monday folded at Tuesday's first commit; Tuesday is not complete yet.
        #expect(usage.dailyRows(for: key).map(\.day) == [forecastMonday / 86_400])
        clock.set(forecastMonday + 2 * 86_400 + 60)
        usage.commit()
        let rows = usage.dailyRows(for: key)
        #expect(rows.map(\.day) == [forecastMonday / 86_400, forecastMonday / 86_400 + 1])
        // Monday: 22 hourly intervals (02:00–23:00); Tuesday 24, but the one from Monday 23:00 crosses midnight.
        #expect(rows.map(\.observed) == [22, 24] && rows.map(\.usable) == [22, 23])
        #expect(rows[1].flags.contains(.ambiguous))
        #expect(rows.map(\.exposure) == [22 * 3_600, 24 * 3_600])
        #expect(rows[0].flags.contains(.start))
        usage.commit()
        #expect(usage.dailyRows(for: key) == rows)
        let restarted = history(clock)
        #expect(restarted.dailyRows(for: key) == rows)
        clock.set(forecastMonday + 3 * 86_400 + 60)
        restarted.commit()
        #expect(restarted.dailyRows(for: key) == rows)
        let mode = try FileManager.default.attributesOfItem(atPath: usage.dailyURL.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        let text = try String(contentsOf: usage.dailyURL, encoding: .utf8)
        #expect(text.hasPrefix("{") && !text.contains("example"))
    }

    @Test("Retention keeps 730 days; a partly pruned earliest day stays frozen; no overlap with today")
    func retention() {
        let today = 30_000
        var old = (0..<800).map { UsageDailyRow(day: today - 800 + $0, offsetMinutes: 0) }
        old[790].usable = 99
        let kept = UsageDailyRollup.merge(old, bins: [], key: key, today: today)
        #expect(kept.first?.day == today - 729 && kept.last?.day == today - 1 && kept.count == 729)
        // Bins begin partway through day `today - 10`: that frozen row stays, later days are replaced.
        let readings: [UsageHistory.Observation] = (0..<30).map { (index: Int) in
            UsageHistory.Observation(at: (today - 10) * 86_400 + 72_000 + index * 3_600, used: Double(index), resetsAt: nil,
                                     offsetMinutes: 0, segment: 1, boundary: index == 0 ? .start : .continued)
        }
        var bins = UsageHistory.bins(from: readings, size: 3_600)
        let merged = UsageDailyRollup.merge(kept, bins: bins, key: key, today: today)
        #expect(merged.first { $0.day == today - 10 }?.usable == 99)
        #expect(merged.first { $0.day == today - 9 }?.usable == 23)
        #expect(merged.allSatisfy { $0.day < today } && Set(merged.map(\.day)).count == merged.count)
        // Intervals crossing midnight (2) or an offset change (2) are observed but never eligible.
        bins[5].offsetMinutes = 60
        let ambiguous = UsageDailyRollup.rows(from: bins, key: key, today: today)
        #expect(ambiguous.contains { $0.flags.contains(.ambiguous) })
        #expect(ambiguous.reduce(0) { $0 + $1.observed } == 29 && ambiguous.reduce(0) { $0 + $1.usable } == 25)
    }

    @Test("Off stops folding and keeps rows; on resumes; delete clears all three files")
    func toggleAndDelete() {
        defer { cleanup() }
        let clock = Clock()
        let usage = history(clock)
        record(usage, clock, from: forecastMonday + 3_600, hours: 10)
        usage.isEnabled = false
        clock.set(forecastMonday + 86_400 + 60)
        usage.commit()
        #expect(usage.dailyRows(for: key).isEmpty)
        usage.isEnabled = true
        usage.commit()
        #expect(usage.dailyRows(for: key).count == 1)
        let generation = usage.generation
        usage.deleteAll()
        #expect(usage.generation == generation + 1 && usage.dailyRows(for: key).isEmpty)
        for url in [usage.rawURL, usage.summaryURL, usage.dailyURL] { #expect(!FileManager.default.fileExists(atPath: url.path)) }
        #expect(history(clock).dailyRows(for: key).isEmpty)
    }

    @Test("Account replacement clears only that slot's daily rows")
    func replacement() {
        defer { cleanup() }
        let clock = Clock()
        let usage = history(clock)
        record(usage, clock, from: forecastMonday + 3_600, hours: 5)
        record(usage, clock, from: forecastMonday + 6 * 3_600, hours: 5, key: other)
        clock.set(forecastMonday + 86_400 + 60)
        usage.commit()
        #expect(usage.dailyRows(for: key).count == 1 && usage.dailyRows(for: other).count == 1)
        usage.clear(provider: "codex", slot: "codex")
        usage.commit()
        #expect(usage.dailyRows(for: key).isEmpty && usage.dailyRows(for: other).count == 1)
        #expect(history(clock).dailyRows(for: key).isEmpty)
    }

    @Test("Forecasts: computed off-main per batch, hidden when off, voided by delete, replacement and in-flight changes")
    func forecasterLifecycle() async throws {
        defer { cleanup() }
        let clock = Clock()
        let observations = weeklyObservations(weeks: 12, rate: officeHours)
        let end = observations.last!.at + 7 * 3_600
        clock.set(end)
        // Twelve weeks of folded bins, written as an LH1 summaries file, then readings this week.
        struct Stream: Encodable { let k: QuotaKey; let o: [UsageHistory.Bin] }
        struct File: Encodable { var v = 1; let streams: [Stream] }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(File(streams: [Stream(k: key, o: UsageHistory.bins(from: observations, size: 3_600))]))
            .write(to: directory.appendingPathComponent("usage-summaries.json"))
        let usage = history(clock)
        let forecaster = QuotaForecaster(usage: usage, now: clock.now, timeZone: utc)
        let quota = QuotaHistory(fileURL: directory.appendingPathComponent("quota-history.json"), now: clock.now,
                                 usage: usage, forecaster: forecaster)
        await forecaster.settle()
        #expect(forecaster.forecast(for: key) == nil)  // the latest reading is past its reset
        let reset = Date(timeIntervalSince1970: TimeInterval(forecastMonday + 13 * 604_800))
        let window = UsageWindow(durationMinutes: 10_080, usedPercent: 0, resetsAt: reset, observedAt: clock.now())
        quota.record(window, for: key)
        await forecaster.settle()
        let learned = try #require(forecaster.forecast(for: key))
        #expect(learned.observedAt == window.observedAt && learned.targetAt == reset)
        #expect(learned.state != .learning)

        // The popup matches the reading on screen, including ones history skipped: shown up to
        // 10 min after the recorded reading with the same used percent and a reset within 60 s
        // (Claude's jitter by a second). Older, different or stale readings show nothing.
        let shown = { (offset: TimeInterval, used: Double, jitter: TimeInterval) in
            forecaster.forecast(for: key, window: UsageWindow(durationMinutes: 10_080, usedPercent: used,
                                                              resetsAt: reset.addingTimeInterval(jitter),
                                                              observedAt: window.observedAt.addingTimeInterval(offset)))
        }
        #expect(shown(0, 0, 0) == learned)
        #expect(shown(21.4, 0, 0.98) == learned)
        #expect(shown(30, 0, -0.5) == learned)
        #expect(shown(30, 1, 0) == nil)
        #expect(shown(-5, 0, 0) == nil)
        #expect(shown(601, 0, 0) == nil)
        #expect(shown(30, 0, 3_600) == nil)

        usage.isEnabled = false
        #expect(forecaster.forecast(for: key) == nil)
        usage.isEnabled = true
        #expect(forecaster.forecast(for: key) == learned)

        usage.clear(provider: "codex", slot: "codex")
        #expect(forecaster.forecast(for: key) == nil)
        forecaster.update()
        await forecaster.settle()
        #expect(forecaster.forecast(for: key) == nil)

        // A result computed before deletion is discarded.
        clock.set(end + 3_600)
        quota.record(UsageWindow(durationMinutes: 10_080, usedPercent: 1, resetsAt: reset, observedAt: clock.now()), for: key)
        usage.deleteAll()
        await forecaster.settle()
        #expect(forecaster.forecast(for: key) == nil && forecaster.results.isEmpty)
    }
}

@Suite("Learned forecast resources")
struct QuotaForecastResourceTests {
    /// 16 streams at maximum retention: 8 five-hour (15-minute bins), 8 weekly (hourly bins), 182 days each,
    /// plus 732 daily rows each. Prints bytes and timings; asserts the plan's ceilings.
    @Test("Synthetic maximum retention stays within the size and time ceilings")
    func ceilings() throws {
        let end = forecastMonday + 200 * 86_400
        let start = end - 182 * 86_400
        let utc = TimeZone(secondsFromGMT: 0)!
        var inputs: [QuotaForecastReplay.Input] = []
        var allRows: [[UsageDailyRow]] = []
        for stream in 0..<16 {
            let short = stream < 8
            let key = QuotaKey(provider: "codex", slot: "s\(stream)", durationMinutes: short ? 300 : 10_080)
            let length = short ? 18_000 : 604_800
            let step = short ? 900 : 3_600
            var observations: [UsageHistory.Observation] = []
            var at = start
            while at < end {
                let segment = at - (at - start) % length
                let used = Double((at - segment) / step) * (short ? 0.4 : 0.3) * (1 + Double(stream % 3) * 0.1)
                observations.append(.init(at: at, used: min(100, used), resetsAt: segment + length, offsetMinutes: 0,
                                          segment: segment, boundary: at == start ? .start : (at == segment ? .reset : .continued)))
                at += step
            }
            let rows = (0..<732).map { index in
                var row = UsageDailyRow(day: end / 86_400 - 732 + index, offsetMinutes: 0)
                row.observed = 10; row.usable = 10; row.usableExposure = 36_000; row.exposure = 40_000; row.largestGap = step
                return row
            }
            allRows.append(rows)
            inputs.append(.init(key: key, bins: UsageHistory.bins(from: observations, size: step), rows: rows,
                                now: Date(timeIntervalSince1970: TimeInterval(end)), timeZone: utc))
        }
        struct Stream<Item: Encodable>: Encodable { let k: QuotaKey; let o: [Item] }
        struct File<Item: Encodable>: Encodable { var v = 1; let streams: [Stream<Item>] }
        let dailyBytes = try JSONEncoder().encode(File(streams: zip(inputs, allRows).map { Stream(k: $0.key, o: $1) })).count
        let binBytes = try JSONEncoder().encode(File(streams: inputs.map { Stream(k: $0.key, o: $0.bins) })).count
        let clock = ContinuousClock()
        var perStream: [Duration] = []
        let cold = clock.measure {
            for input in inputs { perStream.append(clock.measure { _ = QuotaForecastReplay.forecast(input) }) }
        }
        let fold = clock.measure {
            for (input, rows) in zip(inputs, allRows) { _ = UsageDailyRollup.merge(rows, bins: input.bins, key: input.key, today: end / 86_400) }
        }
        let sorted = perStream.sorted()
        let p95 = sorted[Int(Double(sorted.count - 1) * 0.95)]
        print("LF1 resources: daily \(dailyBytes) B, summaries \(binBytes) B, cold replay \(cold), per-stream p95 \(p95), fold all \(fold)")
        #expect(dailyBytes <= 2 * 1_048_576)
        #expect(dailyBytes + binBytes <= 64 * 1_048_576)
        #expect(cold < .seconds(10))
    }
}
