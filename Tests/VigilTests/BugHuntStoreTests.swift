import Foundation
import Testing
@testable import Vigil

private let huntDate = Date(timeIntervalSince1970: 1_800_000_000)

private func huntWindow(_ used: Double, at: Date = huntDate, reset: Date? = nil, minutes: Int = 300) -> UsageWindow {
    UsageWindow(durationMinutes: minutes, usedPercent: used,
                resetsAt: reset ?? huntDate.addingTimeInterval(9_000), observedAt: at)
}

private func huntSnapshot(_ identity: String?, used: Double, at: Date = huntDate, weekly: UsageWindow? = nil) -> CodexUsageSnapshot {
    CodexUsageSnapshot(limitID: "codex", fiveHour: huntWindow(used, at: at), weekly: weekly,
                       accountID: identity, receivedAt: at)
}

private actor HuntProbe {
    var readings: [CodexUsageSnapshot]
    init(_ readings: [CodexUsageSnapshot]) { self.readings = readings }
    func read(_ account: CodexAccountID) async throws -> CodexUsageSnapshot {
        guard account == .codex, !readings.isEmpty else { throw CodexUsageError.timedOut }
        return readings.removeFirst()
    }
}

@MainActor
@Suite("Bug hunt: usage stores and readout")
struct BugHuntStoreTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-bughunt-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Wait for an observable result, not an assumed number of executor turns.
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        try #require(condition(), "Store did not reach the expected state within ten seconds")
    }

    @Test("A missing Codex identity cannot bridge two different accounts")
    func missingIdentityBridge() {
        var row = CodexUsageRow(account: .codex)
        row.apply(huntSnapshot("account-a", used: 10, weekly: huntWindow(88, minutes: 10_080)))
        row.apply(huntSnapshot(nil, used: 20, at: huntDate.addingTimeInterval(15)))
        row.apply(huntSnapshot("account-b", used: 30, at: huntDate.addingTimeInterval(30)))
        // It may hold A as previous-account data, or accept B without A's weekly limit.
        #expect(row.previousAccount || row.snapshot?.weekly == nil)
        // Confirming B drops A's weekly limit rather than keeping it under B.
        row.apply(huntSnapshot("account-b", used: 40, at: huntDate.addingTimeInterval(45)))
        #expect(!row.previousAccount && row.snapshot?.accountID == "account-b" && row.snapshot?.weekly == nil)
    }

    @Test("Confirmed Codex identity replacement drops the old account's missing windows")
    func confirmedIdentityReplacement() {
        var row = CodexUsageRow(account: .codex)
        row.apply(huntSnapshot("account-a", used: 10, weekly: huntWindow(88, minutes: 10_080)))
        let changed = huntSnapshot("account-b", used: 30, at: huntDate.addingTimeInterval(15))
        row.apply(changed)
        #expect(row.previousAccount && row.snapshot?.accountID == "account-a")
        row.apply(changed)
        #expect(!row.previousAccount && row.snapshot?.accountID == "account-b")
        #expect(row.snapshot?.weekly == nil)
    }

    @Test("Changing the Codex slot's account must not combine their recent burn rates")
    func resetSeparatesAccountHistory() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = QuotaHistory(fileURL: dir.appendingPathComponent("history.json"), now: { huntDate })
        let script = HuntProbe([
            huntSnapshot("account-a", used: 10, at: huntDate.addingTimeInterval(-1_800)),
            huntSnapshot("account-b", used: 30),
        ])
        let instant = ContinuousClock.now
        let store = CodexUsageStore(clock: { instant }, wallClock: { huntDate }, probe: script.read, history: history)
        defer { store.stop() }
        store.setEnabled(false, for: .codex2)
        store.start(scheduleTimer: false)
        try await waitUntil { store.row(for: .codex).snapshot?.accountID == "account-a" }
        store.reset(.codex) // Same API used when a configured account folder changes.
        try await waitUntil { store.row(for: .codex).snapshot?.accountID == "account-b" }
        let key = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)
        let current = try #require(store.row(for: .codex).snapshot?.fiveHour)
        let evidence = history.evidence(for: key, window: current)
        #expect(evidence.recent.count == 1)
        #expect(history.samples(for: key).map(\.used) == [30])
    }

    @Test("First use after a not-started reading is not an unexpected reset jump")
    func firstUseAfterIdle() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = QuotaHistory(fileURL: dir.appendingPathComponent("history.json"), now: { huntDate })
        let key = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)
        let idleAt = huntDate.addingTimeInterval(-900)
        let idle = huntWindow(0, at: idleAt, reset: idleAt.addingTimeInterval(18_000))
        // A 15-minute cadence, first use one minute before this successful reading.
        let active = huntWindow(3, reset: huntDate.addingTimeInterval(17_940))
        #expect(idle.isNotStarted && !active.isNotStarted)
        history.record(idle, for: key)
        history.record(active, for: key)
        #expect(history.evidence(for: key, window: active).invalidation == nil)
        // The idle reading belongs to no window of use, so the recent rate starts fresh.
        #expect(history.evidence(for: key, window: active).recent.count == 1)
    }

    @Test("Not-started tolerance includes exactly two minutes on either side")
    func notStartedBoundary() {
        for offset in [-120.001, -120, 0, 120, 120.001] {
            let reset = huntDate.addingTimeInterval(18_000 + offset)
            #expect(huntWindow(0, reset: reset).isNotStarted == (abs(offset) <= 120))
            #expect(!huntWindow(0.001, reset: reset).isNotStarted)
        }
    }

    @Test("Unknown cache format versions must not be interpreted as the current schema")
    func futureCacheVersion() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("cache.json")
        let json = #"{"version":999,"accounts":{"codex":{"receivedAt":0,"windows":[{"kind":"fiveHour","durationMinutes":300,"usedPercent":42,"observedAt":0}]}}}"#
        try Data(json.utf8).write(to: path)
        let cache = LastUsageCache(fileURL: path)
        #expect(cache.entry(for: "codex") == nil)
    }

    @Test("Corrupt cache and an unwritable parent leave in-memory updates usable")
    func corruptAndUnwritableCache() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("cache.json")
        try Data("{broken".utf8).write(to: path)
        #expect(LastUsageCache(fileURL: path).entry(for: "codex") == nil)
        // A file used as a parent fails regardless of the test runner's permission level.
        let cache = LastUsageCache(fileURL: path.appendingPathComponent("blocked.json"))
        let entry = LastUsageCache.Entry(receivedAt: huntDate, windows: [.init(.fiveHour, huntWindow(20))])
        cache.save(entry, for: "codex")
        #expect(cache.entry(for: "codex") == entry)
        cache.remove("codex")
        #expect(cache.entry(for: "codex") == nil)
        #expect(try String(contentsOf: path, encoding: .utf8) == "{broken")
    }

    @Test("Expired banked credits are removed at the exact instant while unknown expiries survive")
    func cachedCreditExpiry() {
        let entry = LastUsageCache.Entry(receivedAt: huntDate, windows: [.init(.weekly, huntWindow(30, minutes: 10_080))],
                                        resets: .init(count: 4, expiries: [huntDate.addingTimeInterval(-1), huntDate, nil]))
        #expect(entry.live(at: huntDate)?.resets == .init(count: 2, expiries: [nil]))
    }

    @Test("Fractional provider durations are rejected rather than truncated into real windows")
    func fractionalDurationRejected() throws {
        let data = Data(#"{"rateLimits":{"limitId":"codex","primary":{"windowDurationMins":300.9,"usedPercent":12}}}"#.utf8)
        #expect(throws: CodexUsageError.invalidLimits) {
            try CodexUsageParser.snapshot(from: data, receivedAt: huntDate)
        }
        // A fractional duration is invalid even when it matches no known window.
        let other = Data(#"{"rateLimits":{"limitId":"codex","primary":{"windowDurationMins":300,"usedPercent":12},"secondary":{"windowDurationMins":43.5,"usedPercent":1}}}"#.utf8)
        #expect(throws: CodexUsageError.invalidLimits) { try CodexUsageParser.snapshot(from: other) }
        for huge in ["1e100", "-1e100", "9.3e18"] {
            let data = Data(#"{"rateLimits":{"primary":{"windowDurationMins":\#(huge),"usedPercent":12}}}"#.utf8)
            #expect(throws: CodexUsageError.invalidLimits) { try CodexUsageParser.snapshot(from: data) }
        }
    }

    @Test("Absurd used percents are invalid for Codex and Claude replies")
    func absurdPercentRejected() throws {
        for used in [1_000.0, 1_000.5, 1e100] {
            let object: [String: Any] = ["rateLimits": ["primary": ["windowDurationMins": 300, "usedPercent": used]]]
            let data = try JSONSerialization.data(withJSONObject: object)
            if used <= 1_000 {
                #expect(try CodexUsageParser.snapshot(from: data).fiveHour?.usedPercent == used)
            } else {
                #expect(throws: CodexUsageError.invalidLimits) { try CodexUsageParser.snapshot(from: data) }
            }
            let claude: [String: Any] = ["rate_limits_available": true, "subscription_type": "max",
                                         "rate_limits": ["five_hour": ["utilization": used]]]
            let account = ClaudeAccountInfo(email: "fixture@example.invalid")
            if used <= 1_000 {
                let reading = try ClaudeUsageParser.reading(from: claude, account: account, receivedAt: huntDate)
                #expect(reading.fiveHour == .value(UsageWindow(durationMinutes: 300, usedPercent: used, resetsAt: nil, observedAt: huntDate)))
            } else {
                #expect(throws: ClaudeUsageError.invalidLimits) { try ClaudeUsageParser.reading(from: claude, account: account) }
            }
        }
    }

    @Test("The cache loader drops windows a fresh reply would reject")
    func cacheValidatesWindows() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("cache.json")
        let json = #"{"version":1,"accounts":{"#
            + #""codex":{"receivedAt":0,"windows":[{"kind":"fiveHour","durationMinutes":300,"usedPercent":1e100,"observedAt":0},"#
            + #"{"kind":"weekly","durationMinutes":10080,"usedPercent":42,"observedAt":0}]},"#
            + #""codex2":{"receivedAt":0,"windows":[{"kind":"fiveHour","durationMinutes":300,"usedPercent":-1,"observedAt":0}]},"#
            + #""claude":{"receivedAt":0,"windows":[{"kind":"fiveHour","durationMinutes":0,"usedPercent":5,"observedAt":0}]}}}"#
        try Data(json.utf8).write(to: path)
        let cache = LastUsageCache(fileURL: path)
        #expect(cache.entry(for: "codex")?.windows.map(\.kind) == [.weekly])
        #expect(cache.entry(for: "codex2") == nil && cache.entry(for: "claude") == nil)
        // A fractional or oversized duration fails decoding, so the whole file reads as no cache.
        try Data(json.replacingOccurrences(of: "10080", with: "10080.5").utf8).write(to: path)
        #expect(LastUsageCache(fileURL: path).entry(for: "codex") == nil)
    }

    @Test("Codex rejects duplicate windows and invalid usage but keeps over-100 readings")
    func malformedAndExtremeUsage() throws {
        let duplicate = Data(#"{"rateLimits":{"primary":{"windowDurationMins":300,"usedPercent":1},"secondary":{"windowDurationMins":300,"usedPercent":2}}}"#.utf8)
        #expect(throws: CodexUsageError.invalidLimits) { try CodexUsageParser.snapshot(from: duplicate) }
        for used in [-1.0, 0, 100, 150] {
            let object: [String: Any] = ["rateLimits": ["primary": ["windowDurationMins": 300, "usedPercent": used]]]
            let data = try JSONSerialization.data(withJSONObject: object)
            if used < 0 {
                #expect(throws: CodexUsageError.invalidLimits) { try CodexUsageParser.snapshot(from: data) }
            } else {
                let window = try #require(try CodexUsageParser.snapshot(from: data).fiveHour)
                #expect(window.usedPercent == used)
                #expect(window.barFraction == min(1, used / 100))
            }
        }
    }

    @Test("DST offset changes represent elapsed instants, not a shortened quota window")
    func daylightSavingInstants() throws {
        let start = try #require(ClaudeUsageParser.parseISO8601("2026-10-25T00:30:00+02:00"))
        let reset = try #require(ClaudeUsageParser.parseISO8601("2026-10-25T04:30:00+01:00"))
        let window = huntWindow(0, at: start, reset: reset)
        #expect(reset.timeIntervalSince(start) == 18_000)
        #expect(window.isNotStarted)
        #expect(window.age(at: start.addingTimeInterval(-3_600)) == 0)
        #expect(QuotaPace(window: window, fresh: true, now: reset).average == .resetDue)
    }

    @Test("Removing Claude model limits explicitly clears them; omission retains them as stale")
    func modelDisappearance() {
        func reading(_ models: [ClaudeModelWindow]?, at: Date) -> ClaudeUsageReading {
            ClaudeUsageReading(fiveHour: .absent, weekly: .absent, modelScoped: models, legacyModels: [:],
                               account: ClaudeAccountInfo(email: "fixture@example.invalid"), receivedAt: at)
        }
        var row = ClaudeUsageRow()
        row.apply(reading([ClaudeModelWindow(id: "opus", displayName: "Opus", window: huntWindow(70, minutes: 10_080))], at: huntDate))
        row.apply(reading(nil, at: huntDate.addingTimeInterval(15)))
        #expect(row.snapshot?.models.count == 1 && row.hasPartialStaleWindow)
        row.apply(reading([], at: huntDate.addingTimeInterval(30)))
        #expect(row.snapshot?.models.isEmpty == true && !row.hasPartialStaleWindow)
    }

    @Test("Highest used ties prefer a fresh weekly limit while retained coverage still dims the result")
    func highestTieWithRetainedCoverage() throws {
        let account = MenuBarAccountInput(account: .codex, receivedAt: huntDate, windows: [
            .init(kind: .fiveHour, window: huntWindow(80, at: huntDate.addingTimeInterval(-15))),
            .init(kind: .weekly, window: huntWindow(80, minutes: 10_080)),
        ])
        let preferences = MenuBarPreferences(limits: [MenuBarLimit(.codex, .highest): nil])
        let input = MenuBarInput(aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
                                 codex: account, codex2: .init(account: .codex2, availability: .notSetUp),
                                 claude: .init(account: .claude, availability: .notSetUp), preferences: preferences, now: huntDate)
        let result = MenuBarReadoutFormatter.resolve(input)
        let slot = try #require(result.slots.first)
        #expect(result.slots.count == 1)
        #expect(slot.identity == .window(.codex, .weekly) && slot.degraded)
        #expect(slot.highestRole == .winner && slot.markKind == .weekly)
        var fresh = result
        fresh.slots[0].degraded = false
        #expect(MenuBarImageRenderer.length(for: fresh) == MenuBarImageRenderer.length(for: result))
    }

    @Test("Nonfinite usage never reaches numeric menu-bar rendering")
    func invalidReadoutValues() {
        for value in [Double.nan, .infinity, -.infinity, -1] {
            #expect(MenuBarReadoutFormatter.validPercent(huntWindow(value)) == nil)
        }
        #expect(MenuBarText.percent(1_000) == "999+%")
    }

    @Test("Store adapter keeps account and reset identities out of tooltip and accessibility text")
    func tooltipPrivacy() {
        let instant = ContinuousClock.now
        let store = CodexUsageStore(clock: { instant }, wallClock: { huntDate }, probe: { _ in throw CodexUsageError.timedOut })
        defer { store.stop() }
        let snapshot = CodexUsageSnapshot(limitID: "codex", fiveHour: huntWindow(80), weekly: nil,
            email: "private@example.invalid", accountID: "private-account-id", receivedAt: huntDate,
            bankedResets: BankedResets(count: 1, available: [BankedReset(expiry: huntDate.addingTimeInterval(60), id: "private-credit-id")]))
        store.seedForPreview(.codex, snapshot: snapshot)
        let input = MenuBarInput(aggregate: .idle, counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
            codex: MenuBarInputAdapter.account(.codex, store, nickname: nil),
            codex2: .init(account: .codex2, availability: .notSetUp), claude: .init(account: .claude, availability: .notSetUp),
            preferences: MenuBarPreferences(limits: [MenuBarLimit(.codex, .highest): nil]), now: huntDate)
        let result = MenuBarReadoutFormatter.resolve(input)
        for secret in ["private@example.invalid", "private-account-id", "private-credit-id"] {
            #expect(!result.tooltip.contains(secret))
            #expect(!result.accessibilityValue.contains(secret))
        }
    }
}
