import Foundation
import Testing
@testable import Vigil

/// Hour-aligned, so 15-minute and hourly bins start exactly at t0.
private let t0 = 1_800_000_000

final class HistoryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: TimeInterval(t0))
    private var instant = ContinuousClock().now
    func now() -> Date { lock.withLock { date } }
    func monotonicNow() -> ContinuousClock.Instant { lock.withLock { instant } }
    func set(_ seconds: Int) {
        lock.withLock {
            let target = Date(timeIntervalSince1970: TimeInterval(t0 + seconds))
            instant += .milliseconds(Int64(target.timeIntervalSince(date) * 1_000))
            date = target
        }
    }
}

@MainActor
@Suite("Usage history")
struct UsageHistoryTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-usage-history-\(UUID().uuidString)")
    let weekly = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 10_080)
    let short = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)

    func history(_ clock: HistoryClock) -> UsageHistory {
        UsageHistory(directory: directory, now: clock.now, timeZone: TimeZone(secondsFromGMT: 3_600)!)
    }

    func window(_ minutes: Int, _ used: Double, at: Int, reset: Int?) -> UsageWindow {
        UsageWindow(durationMinutes: minutes, usedPercent: used,
                    resetsAt: reset.map { Date(timeIntervalSince1970: TimeInterval(t0 + $0)) },
                    observedAt: Date(timeIntervalSince1970: TimeInterval(t0 + at)))
    }

    /// Adds a weekly reading at `at` seconds after t0 with the clock moved there.
    func add(_ usage: UsageHistory, _ clock: HistoryClock, _ used: Double, at: Int, key: QuotaKey? = nil,
             boundary: UsageHistory.Boundary = .continued) {
        clock.set(at)
        let key = key ?? weekly
        usage.add(window(key.durationMinutes, used, at: at, reset: at + 3_600), for: key, boundary: boundary)
        usage.commit()
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }

    @Test("Only fresh, usable windows of a reply are recorded, with identity-free 0600 files")
    func freshOnly() throws {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        let quota = QuotaHistory(fileURL: directory.appendingPathComponent("quota-history.json"), now: clock.now, usage: usage)
        let received = Date(timeIntervalSince1970: TimeInterval(t0))
        // The weekly window was retained from an earlier reply, so this reply did not read it.
        quota.record(CodexUsageSnapshot(
            limitID: "codex", fiveHour: window(300, 12, at: 0, reset: 7_200), weekly: window(10_080, 40, at: -300, reset: 86_400),
            email: "person@example.com", accountID: "acct-1", receivedAt: received
        ), slot: .codex, replacingIdentity: false)
        #expect(usage.observations(for: weekly).isEmpty)
        let observation = try #require(usage.observations(for: short).first)
        #expect(observation == .init(at: t0, used: 12, resetsAt: t0 + 7_200, offsetMinutes: 60, segment: t0, boundary: .start))
        // A window without a reset time is unusable and not kept long term.
        clock.set(600)
        quota.record(window(10_080, 3, at: 600, reset: nil), for: weekly)
        #expect(usage.observations(for: weekly).isEmpty)

        let text = try String(contentsOf: usage.rawURL, encoding: .utf8)
        #expect(!text.contains("example") && !text.contains("acct"))
        let mode = try FileManager.default.attributesOfItem(atPath: usage.rawURL.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        // Another login on the slot clears its history; it is never carried over.
        quota.record(CodexUsageSnapshot(limitID: "codex", fiveHour: window(300, 1, at: 600, reset: 7_200), weekly: nil,
                                        receivedAt: Date(timeIntervalSince1970: TimeInterval(t0 + 600))),
                     slot: .codex, replacingIdentity: true)
        #expect(usage.observations(for: short).map(\.used) == [1])
    }

    @Test("Cached launch values, stale, duplicate and too-close readings are not recorded")
    func cachedAndStale() async throws {
        defer { cleanup() }
        let cacheURL = directory.appendingPathComponent("last-usage.json")
        let readAt = Date(timeIntervalSince1970: TimeInterval(t0 - 3_600))
        let snapshot: @Sendable (Date, Double) -> CodexUsageSnapshot = { date, used in
            CodexUsageSnapshot(limitID: "codex",
                               fiveHour: UsageWindow(durationMinutes: 300, usedPercent: used,
                                                     resetsAt: date.addingTimeInterval(7_200), observedAt: date),
                               weekly: nil, receivedAt: date)
        }
        let primeClock = HistoryClock()
        let prime = CodexUsageStore(clock: primeClock.monotonicNow, wallClock: primeClock.now,
                                    probe: { _ in snapshot(readAt, 70) }, lastUsage: LastUsageCache(fileURL: cacheURL))
        prime.start(scheduleTimer: false)
        for _ in 0..<20 { await Task.yield() }
        prime.stop()

        let clock = HistoryClock()
        let usage = history(clock)
        let quota = QuotaHistory(fileURL: directory.appendingPathComponent("quota-history.json"), now: clock.now, usage: usage)
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.now,
                                    probe: { _ in snapshot(Date(timeIntervalSince1970: TimeInterval(t0)), 20) },
                                    history: quota, lastUsage: LastUsageCache(fileURL: cacheURL))
        store.start(scheduleTimer: false)
        #expect(store.row(for: .codex).isCached)
        #expect(usage.observations(for: short).isEmpty)
        for _ in 0..<20 { await Task.yield() }
        store.stop()
        #expect(usage.observations(for: short).map(\.used) == [20])

        // Stale: read more than ten minutes before now.
        clock.set(1_200)
        usage.add(window(300, 25, at: 500, reset: 7_200), for: short, boundary: .continued)
        // Duplicate time, and a continued reading under a minute later.
        usage.add(window(300, 25, at: 0, reset: 7_200), for: short, boundary: .continued)
        usage.add(window(300, 25, at: 1_150, reset: 7_200), for: short, boundary: .continued)
        usage.add(window(300, 26, at: 1_200, reset: 7_200), for: short, boundary: .continued)
        #expect(usage.observations(for: short).map(\.used) == [20, 25])
        // A boundary reading is kept even when close.
        usage.add(window(300, 1, at: 1_210, reset: 19_200), for: short, boundary: .reset)
        #expect(usage.observations(for: short).map(\.used) == [20, 25, 1])
    }

    @Test("Bins split at 15-minute boundaries and resets; intervals belong whole to their later bin")
    func binMath() throws {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        add(usage, clock, 10, at: 0, key: short)
        add(usage, clock, 12, at: 600, key: short)
        add(usage, clock, 15, at: 1_200, key: short)
        add(usage, clock, 30, at: 12_000, key: short) // three-hour gap
        add(usage, clock, 2, at: 12_100, key: short, boundary: .reset)
        add(usage, clock, 100, at: 12_200, key: short)
        let bins = usage.bins(for: short)
        #expect(bins.map(\.start) == [t0, t0 + 900, t0 + 11_700, t0 + 11_700])
        #expect(bins.map(\.count) == [2, 1, 1, 2])
        #expect(bins.map(\.delta) == [2, 3, 15, 98])
        #expect(bins.map(\.covered) == [600, 600, 10_800, 100])
        #expect(bins.map(\.largestGap) == [600, 600, 10_800, 100])
        #expect(bins.map(\.deltaFrom) == [t0, t0 + 600, t0 + 1_200, t0 + 12_100])
        #expect(bins[0].flags == .start && bins[1].flags == [] && bins[3].flags == [.reset, .capped])
        #expect(bins[1].firstAt == t0 + 1_200 && bins[1].lastUsed == 15 && bins[0].offsetMinutes == 60)

        let segments = usage.segments(for: short)
        #expect(segments.count == 2)
        #expect(segments[0] == .init(id: t0, began: .start, startAt: t0, endAt: t0 + 12_000, firstUsed: 10, lastUsed: 30,
                                     resetsAt: t0 + 15_600, count: 4, delta: 20, covered: 12_000, largestGap: 10_800, capped: false))
        #expect(segments[1].id == t0 + 12_100 && segments[1].began == .reset && segments[1].capped && segments[1].delta == 98)

        // Weekly windows use hourly bins.
        add(usage, clock, 1, at: 12_300)
        add(usage, clock, 2, at: 12_300 + 2_400)
        #expect(usage.bins(for: weekly).map(\.start) == [t0 + 10_800, t0 + 14_400])
    }

    @Test("QuotaHistory's reset and continuity rules start new segments")
    func resetSegmentation() {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        let quota = QuotaHistory(fileURL: directory.appendingPathComponent("quota-history.json"), now: clock.now, usage: usage)
        func record(_ used: Double, at: Int, reset: Int) {
            clock.set(at)
            quota.record(window(10_080, used, at: at, reset: reset), for: weekly)
        }
        record(10, at: 0, reset: 7_200)
        record(20, at: 3_600, reset: 7_200)
        record(1, at: 7_260, reset: 7_200 + 604_800)          // the reset passed: new window
        record(5, at: 10_800, reset: 7_200 + 604_800 + 1_200)  // unexpected 20-minute shift
        record(6, at: 14_400, reset: 7_200 + 604_800 + 1_200)
        #expect(usage.observations(for: weekly).map(\.boundary) == [.start, .continued, .reset, .broken, .continued])
        let segments = usage.segments(for: weekly)
        #expect(segments.map(\.began) == [.start, .reset, .broken])
        #expect(segments.map(\.id) == [t0, t0 + 7_260, t0 + 10_800])
        #expect(segments.map(\.delta) == [10, 0, 1])
    }

    @Test("Raw readings fold into stored summaries after 14 days; totals are preserved")
    func rawPruning() throws {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        let hours = 15 * 24
        for hour in 0...hours { add(usage, clock, Double(hour) / 10, at: hour * 3_600 + 30) }
        let now = t0 + hours * 3_600 + 30
        let raw = usage.observations(for: weekly)
        #expect(raw.first!.at >= now - 14 * 86_400)
        #expect(raw.count <= 14 * 24 + 1)
        #expect(FileManager.default.fileExists(atPath: usage.summaryURL.path))

        let bins = usage.bins(for: weekly)
        #expect(bins.reduce(0) { $0 + $1.count } == hours + 1)
        #expect(Set(bins.map(\.start)).count == bins.count)
        let segment = try #require(usage.segments(for: weekly).first)
        #expect(usage.segments(for: weekly).count == 1)
        #expect(abs(segment.delta - Double(hours) / 10) < 1e-9 && segment.covered == hours * 3_600)

        // A relaunch reads both files back to the same bins.
        #expect(history(clock).bins(for: weekly) == bins)
    }

    @Test("Summaries older than 26 weeks are pruned on write and at launch")
    func summaryPruning() throws {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        add(usage, clock, 5, at: 0)
        add(usage, clock, 6, at: 15 * 86_400)
        #expect(usage.observations(for: weekly).map(\.used) == [6])
        #expect(usage.bins(for: weekly).count == 2)

        clock.set(182 * 86_400 + 3_600)
        let relaunched = history(clock)
        #expect(relaunched.bins(for: weekly).map(\.lastUsed) == [6])
        let text = try String(contentsOf: relaunched.summaryURL, encoding: .utf8)
        #expect(!text.contains("[\(t0),"))

        add(relaunched, clock, 7, at: 197 * 86_400 + 7_200)
        #expect(relaunched.bins(for: weekly).map(\.lastUsed) == [7])
    }

    @Test("Switching collection off stops recording and keeps saved history")
    func disable() {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        add(usage, clock, 5, at: 0)
        usage.isEnabled = false
        add(usage, clock, 6, at: 600)
        #expect(usage.observations(for: weekly).map(\.used) == [5])
        #expect(FileManager.default.fileExists(atPath: usage.rawURL.path))
        usage.isEnabled = true
        add(usage, clock, 7, at: 1_200)
        #expect(usage.observations(for: weekly).map(\.used) == [5, 7])
    }

    @Test("Delete removes raw readings, summaries and both files")
    func deleteAll() {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        add(usage, clock, 5, at: 0)
        add(usage, clock, 6, at: 15 * 86_400)
        #expect(FileManager.default.fileExists(atPath: usage.summaryURL.path))
        usage.deleteAll()
        #expect(usage.observations(for: weekly).isEmpty && usage.bins(for: weekly).isEmpty)
        for url in [usage.rawURL, usage.summaryURL] { #expect(!FileManager.default.fileExists(atPath: url.path)) }
        #expect(history(clock).bins(for: weekly).isEmpty)
        add(usage, clock, 7, at: 15 * 86_400 + 600)
        #expect(usage.observations(for: weekly).map(\.used) == [7])
        #expect(usage.observations(for: weekly).first?.boundary == .start)
    }

    @Test("A corrupt file is ignored and rewritten valid")
    func corrupt() throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let clock = HistoryClock()
        for name in ["usage-history.json", "usage-summaries.json"] {
            try Data("{not json".utf8).write(to: directory.appendingPathComponent(name))
        }
        let usage = history(clock)
        #expect(usage.observations(for: weekly).isEmpty && usage.bins(for: weekly).isEmpty)
        for url in [usage.rawURL, usage.summaryURL] {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            #expect(object?["v"] as? Int == 1 && (object?["streams"] as? [Any])?.isEmpty == true)
        }
        add(usage, clock, 5, at: 0)
        #expect(history(clock).observations(for: weekly).map(\.used) == [5])
    }

    @Test("Production history and forecasts follow the system time zone after it changes")
    func followsSystemTimeZone() {
        // `.current` is a launch-time snapshot: after travel it would keep the old offset.
        let usage = UsageHistory(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(usage.timeZone == .autoupdatingCurrent)
        #expect(QuotaForecaster(usage: usage).timeZone == .autoupdatingCurrent)
    }

    func stream(_ index: Int) -> QuotaKey {
        QuotaKey(provider: "test", slot: "s\(index < 10 ? "0" : "")\(index)", durationMinutes: 10_080)
    }

    /// End of t0's local day (+1 h): the last activity of a stream whose newest reading is at t0.
    let dayEnd = 54_000

    @Test("The stream cap is 24")
    func streamCap() {
        defer { cleanup() }
        #expect(UsageHistory.maxStreams == 24)
        let clock = HistoryClock()
        let usage = history(clock)
        for index in 0..<25 { add(usage, clock, 1, at: 0, key: stream(index)) }
        #expect(usage.keys == Set((0..<24).map(stream)))
    }

    @Test("At the cap, a new stream evicts the least recently active stream idle for 30 days")
    func evictsIdleStream() {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        add(usage, clock, 1, at: 0, key: stream(1))
        add(usage, clock, 1, at: 0, key: stream(0))
        add(usage, clock, 1, at: 2 * 86_400, key: stream(2))
        for index in 3..<24 { add(usage, clock, 1, at: 20 * 86_400, key: stream(index)) }
        #expect(usage.keys.count == 24)

        // Idle is measured from the end of the last local day with a row, not the reading itself.
        add(usage, clock, 1, at: dayEnd + 30 * 86_400 - 1, key: stream(24))
        #expect(!usage.keys.contains(stream(24)) && usage.keys.contains(stream(0)))
        // Equal activity breaks by key, never by hash order.
        add(usage, clock, 1, at: dayEnd + 30 * 86_400, key: stream(24))
        #expect(usage.keys.contains(stream(24)) && !usage.keys.contains(stream(0)) && usage.keys.contains(stream(1)))
        add(usage, clock, 1, at: dayEnd + 30 * 86_400, key: stream(25))
        #expect(usage.keys.contains(stream(25)) && !usage.keys.contains(stream(1)))
        // stream 2 has been idle 28 days, so it stays and the new stream is refused.
        add(usage, clock, 1, at: dayEnd + 30 * 86_400, key: stream(26))
        #expect(!usage.keys.contains(stream(26)) && usage.keys.contains(stream(2)))
        add(usage, clock, 1, at: dayEnd + 32 * 86_400, key: stream(26))
        #expect(usage.keys.contains(stream(26)) && !usage.keys.contains(stream(2)))
        add(usage, clock, 1, at: dayEnd + 32 * 86_400, key: stream(27))
        #expect(usage.keys == Set((3..<27).map(stream)))
    }

    @Test("At the cap with no idle stream, a new stream is refused and nothing is evicted")
    func refusesWithoutIdleStream() {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        for index in 0..<24 { add(usage, clock, 1, at: 0, key: stream(index)) }
        let generation = usage.generation
        add(usage, clock, 1, at: 10 * 86_400, key: stream(24))
        #expect(usage.keys == Set((0..<24).map(stream)))
        #expect(usage.observations(for: stream(24)).isEmpty && usage.generation == generation)
        #expect(!usage.takeChanged().contains(stream(24)))
        // Known streams keep recording at the cap.
        add(usage, clock, 2, at: 10 * 86_400, key: stream(0))
        #expect(usage.observations(for: stream(0)).map(\.used) == [1, 2])
    }

    @Test("A stream known only from daily rows is neither refused nor self-evicted at the cap")
    func dailyOnlyStream() {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        add(usage, clock, 1, at: 0, key: stream(0))
        // After 26 weeks only its daily row is left, and it is the most idle stream.
        for index in 1..<24 { add(usage, clock, 1, at: 200 * 86_400, key: stream(index)) }
        let rows = usage.dailyRows(for: stream(0))
        #expect(!rows.isEmpty && usage.bins(for: stream(0)).isEmpty && usage.keys.count == 24)
        let generation = usage.generation

        add(usage, clock, 5, at: 200 * 86_400 + 600, key: stream(0))
        #expect(usage.observations(for: stream(0)).map(\.used) == [5])
        #expect(usage.dailyRows(for: stream(0)) == rows && usage.generation == generation)
        #expect(usage.keys == Set((0..<24).map(stream)))
    }

    @Test("Eviction removes only that stream's raw, summary and daily rows, persists, and bumps the generation")
    func evictionScope() throws {
        defer { cleanup() }
        let clock = HistoryClock()
        let usage = history(clock)
        for at in [0, 600] {
            add(usage, clock, Double(at / 60), at: at, key: stream(0))
            add(usage, clock, Double(at / 60), at: at, key: stream(1))
        }
        for index in 1..<24 { add(usage, clock, 20, at: 31 * 86_400, key: stream(index)) }
        let keptBins = usage.bins(for: stream(1)), keptRows = usage.dailyRows(for: stream(1))
        #expect(!usage.bins(for: stream(0)).isEmpty && !usage.dailyRows(for: stream(0)).isEmpty)
        #expect(!usage.observations(for: stream(1)).isEmpty && !keptRows.isEmpty)
        let generation = usage.generation

        add(usage, clock, 1, at: 31 * 86_400 + 600, key: stream(24))
        #expect(usage.generation == generation + 1)
        #expect(!usage.keys.contains(stream(0)) && usage.keys.contains(stream(24)))
        #expect(usage.observations(for: stream(0)).isEmpty && usage.bins(for: stream(0)).isEmpty
            && usage.dailyRows(for: stream(0)).isEmpty)
        #expect(usage.bins(for: stream(1)) == keptBins && usage.dailyRows(for: stream(1)) == keptRows)
        // Unclaimed changes of the evicted stream go with it.
        #expect(usage.takeChanged() == Set((1..<25).map(stream)))

        let relaunched = history(clock)
        #expect(relaunched.keys == Set((1..<25).map(stream)))
        #expect(relaunched.bins(for: stream(1)) == keptBins && relaunched.dailyRows(for: stream(1)) == keptRows)
        for url in [usage.rawURL, usage.summaryURL, usage.dailyURL] {
            #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("\"s00\""))
        }
    }

    @Test("A corrupted daily offset cannot crash admission at the stream cap")
    func evictionWithCorruptOffset() throws {
        defer { cleanup() }
        let clock = HistoryClock()
        let day = UsageDailyRollup.day(t0, offsetMinutes: 60)
        let row = try JSONEncoder().encode(UsageDailyRow(day: day, offsetMinutes: Int.max))
        let key = try JSONEncoder().encode(stream(0))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let daily = #"{"v":1,"streams":[{"k":\#(String(decoding: key, as: UTF8.self)),"o":[\#(String(decoding: row, as: UTF8.self))]}]}"#
        try Data(daily.utf8).write(to: directory.appendingPathComponent("usage-daily.json"))

        clock.set(86_400)
        let usage = history(clock)
        #expect(usage.dailyRows(for: stream(0)).first?.offsetMinutes == Int.max)
        for index in 1..<24 { add(usage, clock, 1, at: 86_400, key: stream(index)) }
        add(usage, clock, 1, at: 86_400, key: stream(24))
        #expect(usage.keys == Set((1...24).map(stream)))
    }
}
