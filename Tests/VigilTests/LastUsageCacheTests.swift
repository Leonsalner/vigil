import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Vigil

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private final class CacheTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock().now
    private var date = t0

    func monotonicNow() -> ContinuousClock.Instant { lock.withLock { instant } }
    func wallNow() -> Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) {
        lock.withLock {
            instant += .milliseconds(Int64(seconds * 1_000))
            date.addTimeInterval(seconds)
        }
    }
}

private func window(_ minutes: Int, _ used: Double, resets: Date?, at observed: Date) -> UsageWindow {
    UsageWindow(durationMinutes: minutes, usedPercent: used, resetsAt: resets, observedAt: observed)
}

private func codexSnapshot(fiveHour: Double? = 81, weekly: Double? = 40, at date: Date, resets: Date? = nil) -> CodexUsageSnapshot {
    let reset = resets ?? date.addingTimeInterval(3 * 3_600)
    return CodexUsageSnapshot(
        limitID: "codex",
        fiveHour: fiveHour.map { window(300, $0, resets: reset, at: date) },
        weekly: weekly.map { window(10_080, $0, resets: reset.addingTimeInterval(86_400), at: date) },
        email: "person@example.com", accountID: "acct-123456", receivedAt: date, codexVersion: "0.99.0",
        bankedResets: BankedResets(count: 2, available: [BankedReset(expiry: date.addingTimeInterval(86_400), id: "credit-xyz")])
    )
}

private func claudeReading(fiveHour: ClaudeReportedWindow, model: Double? = 55, at date: Date) -> ClaudeUsageReading {
    ClaudeUsageReading(
        fiveHour: fiveHour,
        weekly: .value(window(10_080, 30, resets: date.addingTimeInterval(2 * 86_400), at: date)),
        modelScoped: model.map { [ClaudeModelWindow(id: "fable", displayName: "Fable",
                                                    window: window(10_080, $0, resets: date.addingTimeInterval(2 * 86_400), at: date))] },
        legacyModels: [:],
        account: ClaudeAccountInfo(email: "person@example.com", organization: "Example Org", subscriptionType: "max"),
        subscriptionType: "max", receivedAt: date, claudeVersion: "2.1.300"
    )
}

@MainActor
@Suite("Last usage cache")
struct LastUsageCacheTests {
    private let directory: URL
    private var fileURL: URL { directory.appendingPathComponent("last-usage.json") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-last-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    /// Waits for an observable state, bounded at ten seconds, instead of a fixed number of yields.
    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !(await condition()), ContinuousClock.now < deadline { await Task.yield() }
        return await condition()
    }

    private func codexStore(
        _ cache: LastUsageCache, clock: CacheTestClock, history: QuotaHistory? = nil,
        probe: @escaping CodexUsageStore.Probe
    ) -> CodexUsageStore {
        CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: probe, history: history, lastUsage: cache)
    }

    private func claudeStore(
        _ cache: LastUsageCache, clock: CacheTestClock, history: QuotaHistory? = nil,
        probe: @escaping ClaudeUsageStore.Probe
    ) -> ClaudeUsageStore {
        ClaudeUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: probe, history: history, lastUsage: cache)
    }

    /// A store that ran one successful probe at `at`, so the cache file holds its entry.
    private func primeCodex(_ snapshot: CodexUsageSnapshot) async {
        let clock = CacheTestClock()
        let store = codexStore(LastUsageCache(fileURL: fileURL), clock: clock) { _ in snapshot }
        store.start(scheduleTimer: false)
        _ = await waitUntil { store.rows.allSatisfy { $0.snapshot != nil && !$0.isRefreshing } }
        store.stop()
    }

    @Test("A probe saves an identity-free 0600 file that round-trips")
    func roundTrip() async throws {
        let read = t0.addingTimeInterval(-3_600)
        await primeCodex(codexSnapshot(at: read))
        let clock = CacheTestClock()
        let claude = claudeStore(LastUsageCache(fileURL: fileURL), clock: clock) {
            claudeReading(fiveHour: .value(window(300, 12, resets: read.addingTimeInterval(7_200), at: read)), at: read)
        }
        claude.start(scheduleTimer: false)
        await settle()

        let text = try String(contentsOf: fileURL, encoding: .utf8)
        for secret in ["person@example.com", "acct-123456", "Example Org", "credit-xyz", "max"] {
            #expect(!text.contains(secret), "file must not contain \(secret)")
        }
        let mode = try FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        let reloaded = LastUsageCache(fileURL: fileURL)
        let codex = try #require(reloaded.entry(for: "codex"))
        #expect(codex.receivedAt == read)
        #expect(codex.codexSnapshot.fiveHour == window(300, 81, resets: read.addingTimeInterval(3 * 3_600), at: read))
        #expect(codex.codexSnapshot.weekly?.usedPercent == 40)
        #expect(codex.codexSnapshot.codexVersion == "0.99.0")
        #expect(codex.codexSnapshot.bankedResets?.count == 2)
        #expect(codex.codexSnapshot.bankedResets?.available.map(\.expiry) == [read.addingTimeInterval(86_400)])
        #expect(codex.codexSnapshot.bankedResets?.available.allSatisfy { $0.id == nil } == true)
        let claudeEntry = try #require(reloaded.entry(for: "claude"))
        #expect(claudeEntry.claudeSnapshot.models.map(\.displayName) == ["Fable"])
        #expect(claudeEntry.claudeSnapshot.models.first?.id == "fable")
        #expect(claudeEntry.claudeSnapshot.fiveHour?.usedPercent == 12)
        #expect(claudeEntry.claudeSnapshot.email == nil && claudeEntry.claudeSnapshot.organization == nil)
        #expect(claudeEntry.claudeSnapshot.claudeVersion == "2.1.300")
        #expect(claudeEntry.claudeSnapshot.source.contains("2.1.300"))
    }

    @Test("A cached reset ticket is shown but never actionable; a fresh probe restores Use Reset")
    func cachedTicketNotActionable() async throws {
        await primeCodex(codexSnapshot(at: t0.addingTimeInterval(-600)))
        let clock = CacheTestClock()
        let store = codexStore(LastUsageCache(fileURL: fileURL), clock: clock) { _ in codexSnapshot(at: t0) }
        store.start(scheduleTimer: false)
        let cached = store.row(for: .codex)
        #expect(cached.isCached && cached.snapshot?.bankedResets?.count == 2)
        #expect(cached.snapshot?.codexVersion == "0.99.0")
        if case .available = store.resetAvailability(.codex) { Issue.record("cached ticket must not be actionable") }
        #expect(store.resetAvailability(.codex) == .disabled("Waiting for a fresh read"))
        await settle()
        #expect(!store.row(for: .codex).isCached)
        guard case .available(let request) = store.resetAvailability(.codex) else {
            Issue.record("a fresh probe should make the reset actionable")
            return
        }
        #expect(request.creditID == "credit-xyz")
    }

    @Test("Cached resets whose expiry has passed are dropped from the list and the count")
    func dropsExpiredResets() {
        let read = t0.addingTimeInterval(-3_600)
        let live = [LastUsageCache.Window(.weekly, window(10_080, 40, resets: t0.addingTimeInterval(86_400), at: read))]
        let entry = LastUsageCache.Entry(receivedAt: read, windows: live, version: "0.99.0", resets: .init(
            count: 3, expiries: [t0.addingTimeInterval(-1), t0, t0.addingTimeInterval(60)]))
        let resets = entry.live(at: t0)?.codexSnapshot.bankedResets
        #expect(resets?.count == 1)
        #expect(resets?.available.map(\.expiry) == [t0.addingTimeInterval(60)])
        // A reset with no reported expiry cannot be judged expired; a count beyond the details stays.
        let open = LastUsageCache.Entry(receivedAt: read, windows: live, resets: .init(count: 2, expiries: [nil]))
        #expect(open.live(at: t0)?.resets == .init(count: 2, expiries: [nil]))
        let spent = LastUsageCache.Entry(receivedAt: read, windows: live, resets: .init(count: 1, expiries: [t0]))
        #expect(spent.live(at: t0)?.codexSnapshot.bankedResets?.count == 0)
    }

    @Test("A cache file written before versions and resets still loads")
    func oldFileLoads() throws {
        let json = #"{"version":1,"accounts":{"codex":{"receivedAt":0,"windows":[{"kind":"weekly","durationMinutes":10080,"usedPercent":4,"observedAt":0}]}}}"#
        try Data(json.utf8).write(to: fileURL)
        let entry = try #require(LastUsageCache(fileURL: fileURL).entry(for: "codex"))
        #expect(entry.version == nil && entry.resets == nil && entry.windows.count == 1)
    }

    @Test("Launch seeds cached, stale values aged from receivedAt, while the first probe runs")
    func launchSeedsCached() async throws {
        let read = t0.addingTimeInterval(-3_600)
        await primeCodex(codexSnapshot(at: read))
        let clock = CacheTestClock()
        let history = QuotaHistory(fileURL: directory.appendingPathComponent("history.json"), now: clock.wallNow)
        let store = codexStore(LastUsageCache(fileURL: fileURL), clock: clock, history: history) { _ in
            codexSnapshot(fiveHour: 20, at: t0)
        }
        store.start(scheduleTimer: false)
        let row = store.row(for: .codex)
        #expect(row.isCached && row.isRefreshing)
        #expect(row.snapshot?.fiveHour?.usedPercent == 81)
        #expect(row.snapshot?.email == nil && row.snapshot?.bankedResets?.count == 2)
        #expect(store.isAccountStale(.codex) && store.isStale(.codex))
        #expect(store.age(.codex) == 3_600)
        #expect(store.resetAvailability(.codex) == .disabled("Waiting for a fresh read"))
        #expect(history.samples(for: QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)).isEmpty)

        #expect(await waitUntil { !store.row(for: .codex).isCached && !store.row(for: .codex).isRefreshing })
        let fresh = store.row(for: .codex)
        #expect(!fresh.isCached && fresh.snapshot?.fiveHour?.usedPercent == 20)
        #expect(!store.isAccountStale(.codex))
        #expect(history.samples(for: QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)).map(\.used) == [20])
    }

    @Test("Windows whose reset has passed are dropped; all spent reads as no cache")
    func dropsPassedResets() async throws {
        let read = t0.addingTimeInterval(-3 * 3_600)
        let entry = LastUsageCache.Entry(receivedAt: read, windows: [
            .init(.fiveHour, window(300, 90, resets: t0.addingTimeInterval(-60), at: read)),
            .init(.weekly, window(10_080, 40, resets: t0.addingTimeInterval(86_400), at: read)),
            .init(.model, window(10_080, 70, resets: t0, at: read), modelID: "fable", displayName: "Fable"),
        ])
        #expect(entry.live(at: t0)?.windows.map(\.kind) == [.weekly])
        // No reset time: spent once a whole window has elapsed since observation.
        let noReset = LastUsageCache.Entry(receivedAt: read, windows: [.init(.fiveHour, window(300, 5, resets: nil, at: read))])
        #expect(noReset.live(at: read.addingTimeInterval(299 * 60)) != nil)
        #expect(noReset.live(at: read.addingTimeInterval(300 * 60)) == nil)

        // Every window spent: the panel reads usage as today.
        await primeCodex(codexSnapshot(at: read, resets: t0.addingTimeInterval(-86_400 - 1)))
        let clock = CacheTestClock()
        let store = codexStore(LastUsageCache(fileURL: fileURL), clock: clock) { _ in throw CodexUsageError.timedOut }
        store.start(scheduleTimer: false)
        #expect(store.row(for: .codex).snapshot == nil && !store.row(for: .codex).isCached)
    }

    @Test("The first fresh probe replaces cached values outright, never merging them")
    func replacesNotMerges() async throws {
        let read = t0.addingTimeInterval(-3_600)
        await primeCodex(codexSnapshot(at: read))
        let clock = CacheTestClock()
        // A weekly-only answer would normally retain the old 5h window as stale.
        let codex = codexStore(LastUsageCache(fileURL: fileURL), clock: clock) { _ in codexSnapshot(fiveHour: nil, weekly: 50, at: t0) }
        codex.start(scheduleTimer: false)
        #expect(codex.row(for: .codex).snapshot?.fiveHour != nil)
        await settle()
        let row = codex.row(for: .codex)
        #expect(row.snapshot?.fiveHour == nil && row.snapshot?.weekly?.usedPercent == 50)
        #expect(!row.isCached && !row.hasPartialStaleWindow && !row.previousAccount)
        // The saved entry now matches the fresh reading.
        #expect(LastUsageCache(fileURL: fileURL).entry(for: "codex")?.windows.map(\.kind) == [.weekly])

        // Claude: cached values have no identity, so a reading with one is not a previous account.
        let claudeCache = LastUsageCache(fileURL: fileURL)
        claudeCache.save(LastUsageCache.Entry(receivedAt: read, windows: [
            .init(.fiveHour, window(300, 77, resets: t0.addingTimeInterval(3_600), at: read)),
            .init(.model, window(10_080, 60, resets: t0.addingTimeInterval(86_400), at: read), modelID: "opus", displayName: "Opus"),
        ]), for: "claude")
        let claude = claudeStore(claudeCache, clock: clock) { claudeReading(fiveHour: .absent, model: 10, at: t0) }
        claude.start(scheduleTimer: false)
        #expect(claude.row.isCached && claude.row.snapshot?.models.map(\.id) == ["opus"])
        await settle()
        #expect(!claude.row.isCached && !claude.row.previousAccount && !claude.row.hasPartialStaleWindow)
        #expect(claude.row.snapshot?.fiveHour == nil)
        #expect(claude.row.snapshot?.models.map(\.id) == ["fable"])
        #expect(claude.row.snapshot?.email == "person@example.com")
    }

    @Test("A failed first probe keeps cached values with Couldn't refresh and their age")
    func failureKeepsCached() async throws {
        await primeCodex(codexSnapshot(at: t0.addingTimeInterval(-3 * 3_600), resets: t0.addingTimeInterval(3_600)))
        let clock = CacheTestClock()
        let store = codexStore(LastUsageCache(fileURL: fileURL), clock: clock) { _ in throw CodexUsageError.timedOut }
        store.start(scheduleTimer: false)
        await settle()
        let row = store.row(for: .codex)
        #expect(row.isCached && row.failure == .timedOut && row.snapshot?.fiveHour?.usedPercent == 81)
        #expect(store.age(.codex).map(UsageFormat.age) == "3h")
        #expect(LastUsageCache(fileURL: fileURL).entry(for: "codex") != nil)
    }

    @Test("Cached values never notify; the first fresh probe is the silent baseline")
    func noNotificationFromCache() async throws {
        await primeCodex(codexSnapshot(fiveHour: 95, at: t0.addingTimeInterval(-600)))
        let clock = CacheTestClock()
        // The fresh reply waits on a gate, so the cached state is checked before it can land.
        let gate = ProbeGate()
        let store = codexStore(LastUsageCache(fileURL: fileURL), clock: clock) { _ in
            await gate.wait()
            return codexSnapshot(fiveHour: 96, at: t0)
        }
        var rules = NotificationRules()
        let prefs = NotificationPrefs()
        func evaluate() -> [VigilNotification] {
            let account = MenuBarInputAdapter.account(.codex, store, nickname: nil)
            return rules.evaluate(groups: [], healthy: true, accounts: [account], hold: .automatic, prefs: prefs, now: clock.wallNow()).post
        }
        store.start(scheduleTimer: false)
        let cached = MenuBarInputAdapter.account(.codex, store, nickname: nil)
        #expect(cached.isDegraded && cached.hasReading)
        #expect(evaluate().isEmpty)
        await gate.open()
        #expect(await waitUntil { !MenuBarInputAdapter.account(.codex, store, nickname: nil).isDegraded })
        #expect(evaluate().isEmpty)
        #expect(evaluate().isEmpty)
    }

    @Test("A missing or corrupt file is ignored and later overwritten")
    func corruptOrMissing() async throws {
        let clock = CacheTestClock()
        let missing = codexStore(LastUsageCache(fileURL: fileURL), clock: clock) { _ in throw CodexUsageError.timedOut }
        missing.start(scheduleTimer: false)
        #expect(missing.row(for: .codex).snapshot == nil)

        try Data("{ not json".utf8).write(to: fileURL)
        let corrupt = LastUsageCache(fileURL: fileURL)
        #expect(corrupt.entry(for: "codex") == nil)
        let store = codexStore(corrupt, clock: clock) { _ in codexSnapshot(at: t0) }
        store.start(scheduleTimer: false)
        #expect(store.row(for: .codex).snapshot == nil && !store.row(for: .codex).isCached)
        await settle()
        #expect(LastUsageCache(fileURL: fileURL).entry(for: "codex")?.receivedAt == t0)
    }

    @Test("Disabling, resetting or an unsupported account removes that slot's entry only")
    func removesEntries() async throws {
        let cache = LastUsageCache(fileURL: fileURL)
        let entry = LastUsageCache.Entry(receivedAt: t0, windows: [.init(.weekly, window(10_080, 40, resets: t0.addingTimeInterval(86_400), at: t0))])
        for slot in ["codex", "codex2", "claude", "claude2"] { cache.save(entry, for: slot) }
        let clock = CacheTestClock()

        let codex = codexStore(cache, clock: clock) { account in
            if account == .codex { throw CodexUsageError.unsupportedAccount }
            throw CodexUsageError.timedOut
        }
        codex.start(scheduleTimer: false)
        await settle()
        #expect(codex.row(for: .codex).snapshot == nil && !codex.row(for: .codex).isCached)
        codex.setEnabled(false, for: .codex2)

        let claude = claudeStore(cache, clock: clock) { throw ClaudeUsageError.timedOut }
        claude.setEnabled(false)

        let reloaded = LastUsageCache(fileURL: fileURL)
        #expect(reloaded.entry(for: "codex") == nil)
        #expect(reloaded.entry(for: "codex2") == nil)
        #expect(reloaded.entry(for: "claude") == nil)
        #expect(reloaded.entry(for: "claude2") == entry)
    }

    @Test("Cached caption: time today, Yesterday, a short date beyond, refreshing suffix")
    func cachedCopy() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = calendar.date(bySettingHour: 15, minute: 0, second: 0, of: t0)!
        let today = now.addingTimeInterval(-3_600)
        let time = today.formatted(date: .omitted, time: .shortened)
        #expect(UsageFormat.cachedStamp(today, now: now, calendar: calendar) == time)
        #expect(UsageFormat.cachedStatus(today, now: now, refreshing: true) == "Cached · \(time) · refreshing…")
        #expect(UsageFormat.cachedStatus(today, now: now, refreshing: false) == "Cached · \(time)")
        let yesterday = now.addingTimeInterval(-86_400)
        #expect(UsageFormat.cachedStamp(yesterday, now: now, calendar: calendar) == "Yesterday \(yesterday.formatted(date: .omitted, time: .shortened))")
        let older = now.addingTimeInterval(-3 * 86_400)
        let stamp = UsageFormat.cachedStamp(older, now: now, calendar: calendar)
        #expect(!stamp.hasPrefix("Yesterday") && stamp.hasSuffix(older.formatted(date: .omitted, time: .shortened)) && stamp.count > time.count)
    }

    @Test("Inert light/dark fixtures of a cached and a fresh Codex block")
    func renderFixtures() async throws {
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/cached-limits")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        await primeCodex(codexSnapshot(at: t0.addingTimeInterval(-25 * 60)))
        let clock = CacheTestClock()
        let cached = codexStore(LastUsageCache(fileURL: fileURL), clock: clock) { _ in try await Task.sleep(for: .seconds(60)); throw CodexUsageError.timedOut }
        cached.start(scheduleTimer: false)
        let fresh = codexStore(LastUsageCache(fileURL: directory.appendingPathComponent("other.json")), clock: clock) { _ in
            codexSnapshot(fiveHour: 83, at: t0)
        }
        fresh.start(scheduleTimer: false)
        await settle()
        #expect(cached.row(for: .codex).isCached && !fresh.row(for: .codex).isCached)
        var heights: [CGFloat] = []
        for scheme in [ColorScheme.light, .dark] {
            for (name, store) in [("cached", cached), ("fresh", fresh)] {
                let block = CodexAccountBlock(store: store, account: .codex, name: "Codex 1", now: t0)
                    .frame(width: 348).padding(16).environment(\.colorScheme, scheme)
                    .background(scheme == .dark ? Color(white: 0.12) : Color.white)
                let renderer = ImageRenderer(content: block)
                renderer.scale = 2
                let image = try #require(renderer.nsImage)
                heights.append(image.size.height)
                let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name)-\(scheme).png"))
            }
        }
        #expect(heights.allSatisfy { $0 > 0 })
        cached.stop()
    }
}

/// Holds a fake probe until the test opens it.
private actor ProbeGate {
    private var isOpen = false
    func open() { isOpen = true }
    func wait() async {
        while !isOpen { try? await Task.sleep(for: .milliseconds(5)) }
    }
}
