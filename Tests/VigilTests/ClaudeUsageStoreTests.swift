import Foundation
import Testing
@testable import Vigil

private final class ClaudeTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock().now

    func now() -> ContinuousClock.Instant { lock.withLock { instant } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { instant += .milliseconds(Int64(seconds * 1_000)) }
    }
}

private actor ClaudeProbeScript {
    enum Step: Sendable {
        case success(Double)
        case failure(ClaudeUsageError)
        case thrown
        case wait(Double)
    }

    private var steps: [Step]
    private(set) var calls = 0
    private var waiter: CheckedContinuation<ClaudeUsageReading, any Error>?

    init(_ steps: [Step]) { self.steps = steps }

    static func reading(_ fiveHour: Double, at date: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> ClaudeUsageReading {
        ClaudeUsageReading(
            fiveHour: .value(UsageWindow(durationMinutes: 300, usedPercent: fiveHour, resetsAt: nil, observedAt: date)),
            weekly: .value(UsageWindow(durationMinutes: 10_080, usedPercent: 34, resetsAt: nil, observedAt: date)),
            modelScoped: [],
            legacyModels: [:],
            account: ClaudeAccountInfo(email: "a@example.test", apiProvider: "firstParty"),
            subscriptionType: "max",
            receivedAt: date,
            claudeVersion: "2.1.278"
        )
    }

    func read() async throws -> ClaudeUsageReading {
        calls += 1
        let step = steps.isEmpty ? .failure(.timedOut) : steps.removeFirst()
        switch step {
        case .success(let value): return Self.reading(value)
        case .failure(let error): throw error
        case .thrown: throw CocoaError(.fileReadUnknown)
        case .wait:
            return try await withCheckedThrowingContinuation { waiter = $0 }
        }
    }

    func release(_ value: Double) {
        waiter?.resume(returning: Self.reading(value))
        waiter = nil
    }
}

@MainActor
@Suite("Claude usage store")
struct ClaudeUsageStoreTests {
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    /// Waits for an observable state, bounded at ten seconds, instead of a fixed number of yields.
    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !(await condition()), ContinuousClock.now < deadline { await Task.yield() }
        return await condition()
    }

    @Test("Automatic cadence gates for 300 s and an eight-hour wake causes one refresh")
    func cadenceAndWake() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.success(1), .success(2), .success(3), .success(4)])
        let store = ClaudeUsageStore(clock: clock.now, probe: script.read)
        func done(_ calls: Int) async -> Bool { await script.calls == calls && !store.row.isRefreshing }
        store.start(scheduleTimer: false)
        #expect(await waitUntil { await done(1) })
        clock.advance(299)
        store.handleWake()
        // The cadence gate decides synchronously: no probe was started.
        #expect(!store.row.isRefreshing)
        #expect(await script.calls == 1)
        clock.advance(1)
        store.handleWake()
        #expect(await waitUntil { await done(2) })
        clock.advance(8 * 60 * 60)
        store.handleWake()
        store.handleWake()
        store.refreshIfDue()
        #expect(await waitUntil { await done(3) })
        store.stop()
    }

    @Test("Manual refresh coalesces in flight, observes a 15 s cooldown and resets the automatic due time")
    func manualRefresh() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.wait(1), .success(2), .success(3)])
        let store = ClaudeUsageStore(clock: clock.now, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        #expect(!store.canRefresh)
        #expect(store.refresh() == false)
        await script.release(1)
        await settle()
        #expect(store.refresh() == false)
        clock.advance(15)
        #expect(store.canRefresh)
        #expect(store.refresh())
        await settle()
        #expect(await script.calls == 2)
        clock.advance(290)
        store.refreshIfDue()
        await settle()
        #expect(await script.calls == 2)
        store.stop()
    }

    @Test("Freshness is monotonic: 625 s is fresh, later is stale, age never negative")
    func freshnessBoundary() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.success(1)])
        let store = ClaudeUsageStore(clock: clock.now, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        #expect(!store.isStale)
        #expect(store.age == 0)
        clock.advance(625)
        #expect(!store.isStale)
        clock.advance(0.001)
        #expect(store.isStale)
        store.stop()
    }

    @Test("Failures retain values and show stale; unsupported clears; unknown throws map to protocol failure")
    func failureRetention() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.success(12), .failure(.methodUnavailable), .thrown, .failure(.unsupportedAccount)])
        let store = ClaudeUsageStore(clock: clock.now, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        for expected: ClaudeUsageError in [.methodUnavailable, .protocolFailure] {
            clock.advance(300)
            store.refreshIfDue()
            await settle()
            #expect(store.row.failure == expected)
            #expect(store.row.snapshot?.fiveHour?.usedPercent == 12)
            #expect(store.isStale)
        }
        clock.advance(300)
        store.refreshIfDue()
        await settle()
        #expect(store.row.failure == .unsupportedAccount)
        #expect(store.row.snapshot == nil)
        #expect(store.age == nil)
        store.stop()
    }

    @Test("Unexpected model activity blocks automatic refresh until a manual refresh")
    func unexpectedActivityBlocks() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.failure(.unexpectedActivity), .success(1)])
        let store = ClaudeUsageStore(clock: clock.now, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(600)
        store.handleWake()
        await settle()
        #expect(await script.calls == 1)
        #expect(store.refresh())
        await settle()
        #expect(await script.calls == 2)
        #expect(store.row.failure == nil)
        store.stop()
    }

    @Test("At a 10 minute cadence 1225 s is fresh, later is stale, and automatic refresh waits 600 s")
    func cadenceScaledFreshness() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.success(1), .success(2)])
        let store = ClaudeUsageStore(clock: clock.now, probe: script.read)
        store.cadence = 600
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(599)
        store.refreshIfDue()
        await settle()
        #expect(await script.calls == 1)
        clock.advance(626)
        #expect(!store.isStale)
        clock.advance(0.001)
        #expect(store.isStale)
        store.stop()
    }

    @Test("Panel-open and unified refresh skip a paused row; only an explicit retry clears it")
    func requestRefreshRespectsPause() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.failure(.unexpectedActivity), .success(1), .success(2)])
        let store = ClaudeUsageStore(clock: clock.now, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        #expect(store.isPausedAfterActivity)
        clock.advance(60)
        #expect(store.canRefresh)
        #expect(!store.canRequestRefresh)
        #expect(store.requestRefresh() == false)
        await settle()
        #expect(await script.calls == 1)
        #expect(store.refresh())
        await settle()
        #expect(!store.isPausedAfterActivity)
        #expect(await script.calls == 2)
        clock.advance(15)
        #expect(store.requestRefresh())
        await settle()
        #expect(await script.calls == 3)
        store.stop()
    }

    @Test("Late results after stop are discarded and no probe starts after termination")
    func generationAndTermination() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.wait(1), .success(2)])
        let cleanups = Counter()
        let store = ClaudeUsageStore(clock: clock.now, probe: script.read, terminationCleanup: { cleanups.increment() })
        store.start(scheduleTimer: false)
        await settle()
        store.stopForTermination()
        store.stopForTermination()
        await script.release(1)
        await settle()
        #expect(store.row.snapshot == nil)
        #expect(!store.row.isRefreshing)
        #expect(cleanups.value == 1)
        clock.advance(600)
        store.start(scheduleTimer: false)
        store.handleWake()
        #expect(store.refresh() == false)
        await settle()
        #expect(await script.calls == 1)
    }

    @Test("A failing, stalled or throwing Claude probe leaves Codex rows untouched")
    func independenceFromCodex() async {
        let clock = ClaudeTestClock()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let codexSnapshot = CodexUsageSnapshot(
            limitID: "codex",
            fiveHour: UsageWindow(durationMinutes: 300, usedPercent: 7, resetsAt: nil, observedAt: date),
            weekly: nil, receivedAt: date
        )
        let codex = CodexUsageStore(clock: clock.now, wallClock: { date }, probe: { _ in codexSnapshot })
        codex.start(scheduleTimer: false)
        await settle()
        let codexRows = codex.rows

        for steps: [ClaudeProbeScript.Step] in [[.failure(.timedOut)], [.wait(1)], [.thrown]] {
            let script = ClaudeProbeScript(steps)
            let claude = ClaudeUsageStore(clock: clock.now, probe: script.read)
            claude.start(scheduleTimer: false)
            await settle()
            #expect(codex.rows == codexRows)
            claude.stopForTermination()
            await script.release(1)
        }
        clock.advance(15)
        codex.refreshAll()
        await settle()
        #expect(codex.row(for: .codex).snapshot?.fiveHour?.usedPercent == 7)
        #expect(codex.row(for: .codex).failure == nil)
        codex.stop()
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private actor ClaudeHistoryScript {
    var readings: [ClaudeUsageReading]
    init(_ readings: [ClaudeUsageReading]) { self.readings = readings }
    func read() async throws -> ClaudeUsageReading {
        guard !readings.isEmpty else { throw ClaudeUsageError.timedOut }
        return readings.removeFirst()
    }
}

extension ClaudeUsageStoreTests {
    @Test("History captures raw Claude values, modelScoped precedence and accepted identity replacement")
    func quotaHistoryCapture() async {
        let clock = ClaudeTestClock()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-claude-history-\(UUID())/history.json")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let history = QuotaHistory(fileURL: path, now: { now })
        let five = QuotaKey(provider: "claude", slot: "claude", durationMinutes: 300)
        let week = QuotaKey(provider: "claude", slot: "claude", durationMinutes: 10_080)
        let model = QuotaKey(provider: "claude", slot: "claude", durationMinutes: 10_080, modelID: "scoped")
        func reading(_ offset: Double, email: String = "old@example.test") -> ClaudeUsageReading {
            var r = ClaudeProbeScript.reading(20, at: now.addingTimeInterval(offset))
            r.account.email = email
            return r
        }
        // A cache cannot prove cross-launch identity. First acceptance must not clear it.
        history.record(UsageWindow(durationMinutes: 300, usedPercent: 19, resetsAt: nil, observedAt: now.addingTimeInterval(-100)), for: five)
        var partial = reading(15)
        partial.weekly = .absent
        let mw = UsageWindow(durationMinutes: 10_080, usedPercent: 25, resetsAt: nil, observedAt: partial.receivedAt)
        partial.modelScoped = [ClaudeModelWindow(id: "scoped", displayName: "Model", window: mw)]
        partial.legacyModels = ["ignored": ("Ignored", .value(mw))]
        var legacy = reading(30)
        legacy.fiveHour = .notReported
        legacy.weekly = .absent
        legacy.modelScoped = nil
        let lw = UsageWindow(durationMinutes: 10_080, usedPercent: 30, resetsAt: nil, observedAt: legacy.receivedAt)
        legacy.legacyModels = ["legacy": ("Legacy", .value(lw)), "scoped": ("Model", .absent)]
        let script = ClaudeHistoryScript([reading(0), partial, legacy, reading(45, email: "new@example.test"), reading(60, email: "new@example.test")])
        let store = ClaudeUsageStore(clock: clock.now, probe: script.read, history: history)
        defer { store.stop() }
        store.start(scheduleTimer: false); await settle()
        #expect(history.samples(for: five).count == 2)
        clock.advance(15); #expect(store.refresh()); await settle()
        #expect(history.samples(for: five).count == 3 && history.samples(for: week).count == 1)
        #expect(history.samples(for: model).count == 1)
        #expect(history.samples(for: QuotaKey(provider: "claude", slot: "claude", durationMinutes: 10_080, modelID: "ignored")).isEmpty)
        clock.advance(15); #expect(store.refresh()); await settle()
        #expect(history.samples(for: five).count == 3 && history.samples(for: model).count == 1)
        #expect(history.samples(for: QuotaKey(provider: "claude", slot: "claude", durationMinutes: 10_080, modelID: "legacy")).count == 1)
        clock.advance(15); #expect(store.refresh()); await settle()
        #expect(store.row.previousAccount && history.samples(for: five).count == 3)
        clock.advance(15); #expect(store.refresh()); await settle()
        #expect(!store.row.previousAccount && history.samples(for: five).count == 1 && history.samples(for: model).isEmpty)
        clock.advance(15); #expect(store.refresh()); await settle()
        #expect(store.row.failure == .timedOut && history.samples(for: five).count == 1)
    }

    @Test("History write failure cannot fail a successful quota refresh")
    func historyWriteFailure() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-history-blocked-\(UUID())")
        try Data().write(to: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = QuotaHistory(fileURL: directory.appendingPathComponent("history.json"), now: { now })
        let script = ClaudeProbeScript([.success(20)])
        let clock = ClaudeTestClock()
        let store = ClaudeUsageStore(clock: clock.now, probe: script.read, history: history)
        defer { store.stop() }
        store.start(scheduleTimer: false); await settle()
        #expect(store.row.failure == nil && store.row.lastSuccess != nil)
        #expect(history.samples(for: QuotaKey(provider: "claude", slot: "claude", durationMinutes: 300)).count == 1)
    }

    @Test("The second account stays off until enabled; off stops, clears and never probes")
    func secondAccountEnableDisable() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.success(20), .success(30)])
        let folder = ClaudeConfigFolder(URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true))
        let store = ClaudeUsageStore(
            account: .claude2, configFolder: folder, clock: clock.now, probe: script.read,
            setupCheck: { .init(configExists: true) }
        )
        defer { store.stop() }
        #expect(!store.isEnabled && store.availability == .notSetUp)
        store.start(scheduleTimer: false); await settle()
        #expect(await script.calls == 0)
        #expect(!store.refresh() && !store.requestRefresh())

        store.setEnabled(true)
        store.start(scheduleTimer: false); await settle()
        #expect(await script.calls == 1 && store.row.snapshot != nil && store.availability == .present)

        store.setEnabled(false)
        #expect(store.row.snapshot == nil && store.row.lastSuccess == nil && store.age == nil)
        #expect(store.availability == .notSetUp && !store.refresh())
        clock.advance(600); store.refreshIfDue(); await settle()
        #expect(await script.calls == 1)

        // Re-enabling probes at once: reset cleared the cooldown.
        store.setEnabled(true)
        store.start(scheduleTimer: false); await settle()
        #expect(await script.calls == 2)
    }

    @Test("Disabling Claude 2 during a poll discards its late result before re-enabling")
    func disableDuringPoll() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.wait(90), .success(30)])
        let store = ClaudeUsageStore(account: .claude2, clock: clock.now, probe: script.read,
                                     setupCheck: { .init(configExists: true) })
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        #expect(await waitUntil { await script.calls == 1 })
        store.setEnabled(false)
        await script.release(90)
        await settle()
        #expect(store.row.snapshot == nil)
        #expect(!store.row.isRefreshing && !store.canRefresh)
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        #expect(await waitUntil { store.row.snapshot?.fiveHour?.usedPercent == 30 })
        #expect(await script.calls == 2)
    }

    @Test("The default account can be turned off too, and a missing second folder hides the account")
    func secondAccountFolderMissing() async {
        let clock = ClaudeTestClock()
        let script = ClaudeProbeScript([.success(20)])
        let first = ClaudeUsageStore(clock: clock.now, probe: script.read)
        #expect(first.isEnabled)
        first.setEnabled(false)
        #expect(!first.isEnabled && first.availability == .notSetUp)

        let second = ClaudeUsageStore(account: .claude2, clock: clock.now, probe: script.read, setupCheck: { .init(configExists: false) })
        defer { second.stop() }
        second.setEnabled(true)
        second.start(scheduleTimer: false); await settle()
        #expect(second.availability == .notSetUp)
        #expect(await script.calls == 0)
    }

    @Test("Second-account history uses its own slot; a reset to another login replaces only that slot")
    func secondAccountHistorySlot() async {
        let clock = ClaudeTestClock()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-claude2-history-\(UUID())/history.json")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let history = QuotaHistory(fileURL: path, now: { now })
        let first = QuotaKey(provider: "claude", slot: "claude", durationMinutes: 300)
        let second = QuotaKey(provider: "claude", slot: "claude2", durationMinutes: 300)
        history.record(UsageWindow(durationMinutes: 300, usedPercent: 5, resetsAt: nil, observedAt: now.addingTimeInterval(-100)), for: first)
        func reading(_ offset: Double, email: String) -> ClaudeUsageReading {
            var r = ClaudeProbeScript.reading(20, at: now.addingTimeInterval(offset))
            r.account.email = email
            return r
        }
        let script = ClaudeHistoryScript([reading(0, email: "b@example.test"), reading(30, email: "c@example.test")])
        let store = ClaudeUsageStore(
            account: .claude2, clock: clock.now, probe: script.read, setupCheck: { .init(configExists: true) }, history: history
        )
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false); await settle()
        #expect(history.samples(for: second).count == 1 && history.samples(for: first).count == 1)
        store.reset(); await settle()
        store.refreshIfDue(); await settle()
        #expect(history.samples(for: second).count == 1)
        #expect(history.samples(for: second).first?.observedAt == now.addingTimeInterval(30))
        #expect(history.samples(for: first).count == 1)
    }
}

extension ClaudeUsageStoreTests {
    @Test("A different login after an unsupported account replaces only that slot's history", arguments: [false, true])
    func historyAfterUnsupported(sameLogin: Bool) async {
        let clock = ClaudeTestClock()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("claude-unsupported-\(UUID())/history.json")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let history = QuotaHistory(fileURL: path, now: { now })
        let key = QuotaKey(provider: "claude", slot: "claude", durationMinutes: 300)
        let other = QuotaKey(provider: "claude", slot: "claude2", durationMinutes: 300)
        history.record(ClaudeProbeScript.reading(5).fiveHour.window!, for: other)
        let calls = Counter()
        let store = ClaudeUsageStore(clock: clock.now, probe: {
            calls.increment()
            if calls.value == 2 { throw ClaudeUsageError.unsupportedAccount }
            var reading = ClaudeProbeScript.reading(Double(calls.value), at: now.addingTimeInterval(Double(calls.value)))
            reading.account.email = calls.value == 1 || sameLogin ? "a@example.test" : "b@example.test"
            return reading
        }, history: history)
        defer { store.stop() }
        store.start(scheduleTimer: false)
        #expect(await waitUntil { store.row.lastSuccess != nil })
        clock.advance(15)
        #expect(store.refresh())
        #expect(await waitUntil { store.row.failure == .unsupportedAccount })
        #expect(store.row.snapshot == nil)
        clock.advance(15)
        #expect(store.refresh())
        #expect(await waitUntil { store.row.snapshot != nil && !store.row.isRefreshing })
        #expect(history.samples(for: key).count == (sameLogin ? 2 : 1))
        #expect(history.samples(for: key).last?.used == 3)
        #expect(history.samples(for: other).count == 1)
    }
}
