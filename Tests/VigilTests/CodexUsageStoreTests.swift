import Foundation
import Testing
@testable import Vigil

private final class UsageTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock().now
    private var date = Date(timeIntervalSince1970: 1_800_000_000)

    func monotonicNow() -> ContinuousClock.Instant {
        lock.withLock { instant }
    }

    func wallNow() -> Date {
        lock.withLock { date }
    }

    func advance(_ seconds: TimeInterval) {
        lock.withLock {
            instant += .milliseconds(Int64(seconds * 1_000))
            date.addTimeInterval(seconds)
        }
    }
}

private actor UsageProbeScript {
    enum Step: Sendable {
        case success(CodexUsageSnapshot)
        case failure(CodexUsageError)
        case wait(CodexUsageSnapshot)
    }

    private var steps: [CodexAccountID: [Step]]
    private var calls: [CodexAccountID: Int] = [:]
    private var waiters: [CodexAccountID: CheckedContinuation<CodexUsageSnapshot, any Error>] = [:]

    init(_ steps: [CodexAccountID: [Step]]) {
        self.steps = steps
    }

    func read(_ account: CodexAccountID) async throws -> CodexUsageSnapshot {
        calls[account, default: 0] += 1
        let step = steps[account]?.isEmpty == false ? steps[account]!.removeFirst() : .failure(.timedOut)
        switch step {
        case .success(let snapshot): return snapshot
        case .failure(let error): throw error
        case .wait:
            return try await withCheckedThrowingContinuation { continuation in
                waiters[account] = continuation
            }
        }
    }

    func callCount(_ account: CodexAccountID) -> Int { calls[account, default: 0] }

    func release(_ account: CodexAccountID, with snapshot: CodexUsageSnapshot) {
        waiters.removeValue(forKey: account)?.resume(returning: snapshot)
    }
}

@MainActor
@Suite("Codex usage store")
struct CodexUsageStoreTests {
    private func snapshot(
        account: CodexAccountID,
        at date: Date,
        fiveHour: Double? = 12,
        weekly: Double? = 34,
        email: String? = nil,
        accountID: String? = nil
    ) -> CodexUsageSnapshot {
        func window(_ duration: Int, _ percent: Double?) -> UsageWindow? {
            percent.map { UsageWindow(durationMinutes: duration, usedPercent: $0, resetsAt: date.addingTimeInterval(3_600), observedAt: date) }
        }
        return CodexUsageSnapshot(
            limitID: "codex",
            fiveHour: window(300, fiveHour),
            weekly: window(10_080, weekly),
            email: email,
            accountID: accountID,
            receivedAt: date
        )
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

    @Test("Automatic cadence gates for 300 seconds and an eight-hour wake causes one refresh")
    func automaticCadenceAndWake() async {
        let clock = UsageTestClock()
        let sample = snapshot(account: .codex, at: clock.wallNow())
        let script = UsageProbeScript([.codex: [.success(sample), .success(sample), .success(sample)], .codex2: [.success(sample), .success(sample), .success(sample)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)

        func done(_ calls: Int) async -> Bool {
            await script.callCount(.codex) == calls && !store.row(for: .codex).isRefreshing
        }
        store.start(scheduleTimer: false)
        #expect(await waitUntil { await done(1) })
        store.handleWake()
        // The cadence gate decides synchronously: no probe was started.
        #expect(!store.row(for: .codex).isRefreshing)
        #expect(await script.callCount(.codex) == 1)
        clock.advance(300)
        store.handleWake()
        #expect(await waitUntil { await done(2) })
        clock.advance(8 * 60 * 60)
        store.handleWake()
        store.handleWake()
        #expect(await waitUntil { await done(3) })
        store.stop()
    }

    @Test("Manual refresh coalesces in flight and observes a 15 second cooldown")
    func manualCoalescingAndCooldown() async {
        let clock = UsageTestClock()
        let first = snapshot(account: .codex, at: clock.wallNow())
        let second = snapshot(account: .codex, at: clock.wallNow().addingTimeInterval(15))
        let script = UsageProbeScript([.codex: [.wait(first), .success(second)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        #expect(store.refresh(account: .codex) == false)
        await script.release(.codex, with: first)
        await settle()
        #expect(store.refresh(account: .codex) == false)
        clock.advance(15)
        #expect(store.refresh(account: .codex) == true)
        await settle()
        #expect(await script.callCount(.codex) == 2)
        store.stop()
    }

    @Test("One account failure never blanks the other account")
    func independentFailure() async {
        let clock = UsageTestClock()
        let good = snapshot(account: .codex2, at: clock.wallNow(), fiveHour: 41)
        let script = UsageProbeScript([.codex: [.failure(.loginRequired)], .codex2: [.success(good)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        #expect(store.row(for: .codex).snapshot == nil)
        #expect(store.row(for: .codex).failure == .loginRequired)
        #expect(store.row(for: .codex2).snapshot?.fiveHour?.usedPercent == 41)
        store.stop()
    }

    @Test("A stalled account does not delay the other account")
    func stalledAccountIsIndependent() async {
        let clock = UsageTestClock()
        let stalled = snapshot(account: .codex, at: clock.wallNow())
        let good = snapshot(account: .codex2, at: clock.wallNow(), fiveHour: 55)
        let script = UsageProbeScript([.codex: [.wait(stalled)], .codex2: [.success(good)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        #expect(store.row(for: .codex).isRefreshing)
        #expect(store.row(for: .codex2).snapshot?.fiveHour?.usedPercent == 55)
        store.stop()
        await script.release(.codex, with: stalled)
        await settle()
        #expect(store.row(for: .codex).snapshot == nil)
    }

    @Test("Partial updates retain a previously reported window and become stale")
    func partialWindowRetention() async {
        let clock = UsageTestClock()
        let complete = snapshot(account: .codex, at: clock.wallNow(), fiveHour: 10, weekly: 20)
        let partial = snapshot(account: .codex, at: clock.wallNow().addingTimeInterval(15), fiveHour: 30, weekly: nil)
        let script = UsageProbeScript([.codex: [.success(complete), .success(partial)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(15)
        #expect(store.refresh(account: .codex))
        await settle()
        let row = store.row(for: .codex)
        #expect(row.snapshot?.fiveHour?.usedPercent == 30)
        #expect(row.snapshot?.weekly?.usedPercent == 20)
        #expect(row.hasPartialStaleWindow)
        #expect(store.isStale(.codex))
        store.stop()
    }

    @Test("A retained window does not make the fresh reading account-stale; the cutoff still does")
    func partialWindowAccountStaleness() async {
        let clock = UsageTestClock()
        let complete = snapshot(account: .codex, at: clock.wallNow(), fiveHour: 10, weekly: 20)
        let partial = snapshot(account: .codex, at: clock.wallNow().addingTimeInterval(15), fiveHour: 30, weekly: nil)
        let script = UsageProbeScript([.codex: [.success(complete), .success(partial)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(15)
        #expect(store.refresh(account: .codex))
        await settle()
        #expect(store.row(for: .codex).hasPartialStaleWindow)
        #expect(!store.isAccountStale(.codex))
        clock.advance(620)
        #expect(store.isAccountStale(.codex))
        store.stop()
    }

    @Test("A window the account never reported is absent, not partial or stale")
    func neverReportedWindowIsNotStale() async {
        let clock = UsageTestClock()
        let weeklyOnly = snapshot(account: .codex2, at: clock.wallNow(), fiveHour: nil, weekly: 99)
        let later = snapshot(account: .codex2, at: clock.wallNow().addingTimeInterval(15), fiveHour: nil, weekly: 99.5)
        let script = UsageProbeScript([.codex: [.failure(.loginRequired)], .codex2: [.success(weeklyOnly), .success(later)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        #expect(store.row(for: .codex2).snapshot?.fiveHour == nil)
        #expect(!store.row(for: .codex2).hasPartialStaleWindow)
        #expect(!store.isStale(.codex2))
        clock.advance(15)
        #expect(store.refresh(account: .codex2))
        await settle()
        #expect(store.row(for: .codex2).snapshot?.weekly?.usedPercent == 99.5)
        #expect(!store.row(for: .codex2).hasPartialStaleWindow)
        #expect(!store.isStale(.codex2))
        store.stop()
    }

    @Test("The 620 second stale boundary is exact")
    func staleBoundary() async {
        let clock = UsageTestClock()
        let sample = snapshot(account: .codex, at: clock.wallNow())
        let script = UsageProbeScript([.codex: [.success(sample)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(619.999)
        #expect(!store.isStale(.codex))
        clock.advance(0.001)
        #expect(store.isStale(.codex))
        store.stop()
    }

    @Test("At a 10 minute cadence the stale boundary is 1220 s and automatic refresh waits 600 s")
    func cadenceScaledStaleness() async {
        let clock = UsageTestClock()
        let sample = snapshot(account: .codex, at: clock.wallNow())
        let script = UsageProbeScript([.codex: [.success(sample), .success(sample)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.cadence = 600
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(599)
        store.handleWake()
        await settle()
        #expect(await script.callCount(.codex) == 1)
        #expect(!store.isStale(.codex))
        clock.advance(620.999)
        #expect(!store.isStale(.codex))
        clock.advance(0.001)
        #expect(store.isStale(.codex))
        store.stop()
    }

    @Test("Changing the cadence never probes immediately")
    func cadenceChangeDoesNotProbe() async {
        let clock = UsageTestClock()
        let sample = snapshot(account: .codex, at: clock.wallNow())
        let script = UsageProbeScript([.codex: [.success(sample), .success(sample)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(400)
        store.cadence = 900
        await settle()
        #expect(await script.callCount(.codex) == 1)
        store.handleWake()
        await settle()
        #expect(await script.callCount(.codex) == 1)
        clock.advance(500)
        store.handleWake()
        await settle()
        #expect(await script.callCount(.codex) == 2)
        store.stop()
    }

    @Test("A retained window reports its own observation age, not the account's")
    func retainedWindowOwnAge() async {
        let clock = UsageTestClock()
        let complete = snapshot(account: .codex, at: clock.wallNow(), fiveHour: 10, weekly: 20)
        let partial = snapshot(account: .codex, at: clock.wallNow().addingTimeInterval(720), fiveHour: 30, weekly: nil)
        let script = UsageProbeScript([.codex: [.success(complete), .success(partial)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(720)
        #expect(store.refresh(account: .codex))
        await settle()
        let row = store.row(for: .codex)
        #expect(store.age(.codex) == 0)
        #expect(row.snapshot?.fiveHour.map(store.age(of:)) == 0)
        #expect(row.snapshot?.weekly.map(store.age(of:)) == 720)
        store.stop()
    }

    @Test("Clock rollback clamps displayed age and does not bypass automatic gating")
    func clockRollback() async {
        let clock = UsageTestClock()
        let sample = snapshot(account: .codex, at: clock.wallNow())
        let script = UsageProbeScript([.codex: [.success(sample)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(-60)
        #expect(store.age(.codex) == 0)
        store.handleWake()
        await settle()
        #expect(await script.callCount(.codex) == 1)
        store.stop()
    }

    @Test("Matching verified identities are reported without merging rows")
    func sameAccountWarning() async {
        let clock = UsageTestClock()
        let first = snapshot(account: .codex, at: clock.wallNow(), fiveHour: 10, accountID: "shared")
        let second = snapshot(account: .codex2, at: clock.wallNow(), fiveHour: 20, accountID: "shared")
        let script = UsageProbeScript([.codex: [.success(first)], .codex2: [.success(second)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        #expect(store.reportsSameAccount)
        #expect(store.row(for: .codex).snapshot?.fiveHour?.usedPercent == 10)
        #expect(store.row(for: .codex2).snapshot?.fiveHour?.usedPercent == 20)
        store.stop()
    }

    @Test("Identity change retains the previous account until repeated confirmation")
    func identityChange() async {
        let clock = UsageTestClock()
        let old = snapshot(account: .codex, at: clock.wallNow(), fiveHour: 10, email: "old@example.com")
        let changed = snapshot(account: .codex, at: clock.wallNow().addingTimeInterval(15), fiveHour: 90, weekly: nil, email: "new@example.com")
        let script = UsageProbeScript([.codex: [.success(old), .success(changed), .success(changed)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(15)
        #expect(store.refresh(account: .codex))
        await settle()
        #expect(store.row(for: .codex).snapshot?.fiveHour?.usedPercent == 10)
        #expect(store.row(for: .codex).previousAccount)
        clock.advance(15)
        #expect(store.refresh(account: .codex))
        await settle()
        #expect(store.row(for: .codex).snapshot?.fiveHour?.usedPercent == 90)
        #expect(store.row(for: .codex).snapshot?.weekly == nil)
        #expect(!store.row(for: .codex).previousAccount)
        store.stop()
    }

    @Test("Unsupported accounts clear old data while transient errors retain it")
    func unsupportedClearsOnlyExplicitly() async {
        let clock = UsageTestClock()
        let sample = snapshot(account: .codex, at: clock.wallNow())
        let script = UsageProbeScript([.codex: [.success(sample), .failure(.timedOut), .failure(.unsupportedAccount)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        clock.advance(15)
        #expect(store.refresh(account: .codex))
        await settle()
        #expect(store.row(for: .codex).snapshot != nil)
        clock.advance(15)
        #expect(store.refresh(account: .codex))
        await settle()
        #expect(store.row(for: .codex).snapshot == nil)
        store.stop()
    }

    @Test("Stopping discards late generations and termination prevents future probes")
    func generationDiscardAndTermination() async {
        let clock = UsageTestClock()
        let late = snapshot(account: .codex, at: clock.wallNow())
        let script = UsageProbeScript([.codex: [.wait(late)], .codex2: [.failure(.loginRequired)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        store.start(scheduleTimer: false)
        await settle()
        store.stopForTermination()
        await script.release(.codex, with: late)
        await settle()
        #expect(store.row(for: .codex).snapshot == nil)
        clock.advance(1_000)
        store.handleWake()
        #expect(store.refresh(account: .codex) == false)
        await settle()
        #expect(await script.callCount(.codex) == 1)
    }
}

extension CodexUsageStoreTests {
    @Test("History records only raw accepted fresh windows, unchanged values, and confirmed identity changes")
    func quotaHistoryCapture() async {
        let clock = UsageTestClock()
        let now = clock.wallNow()
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-codex-history-\(UUID())/history.json")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let history = QuotaHistory(fileURL: path, now: clock.wallNow)
        let script = UsageProbeScript([.codex: [
            .success(snapshot(account: .codex, at: now, email: "old@example.test")),
            .success(snapshot(account: .codex, at: now.addingTimeInterval(15), fiveHour: 12, weekly: nil, email: "old@example.test")),
            .success(snapshot(account: .codex, at: now.addingTimeInterval(30), email: "new@example.test")),
            .success(snapshot(account: .codex, at: now.addingTimeInterval(45), email: "new@example.test")),
            .failure(.timedOut)
        ]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read, history: history)
        defer { store.stop() }
        store.start(scheduleTimer: false); await settle()
        let five = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)
        let week = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 10_080)
        #expect(history.samples(for: five).count == 1 && history.samples(for: week).count == 1)
        clock.advance(15); #expect(store.refresh(account: .codex)); await settle()
        #expect(history.samples(for: five).map(\.used) == [12, 12])
        #expect(history.samples(for: week).count == 1 && store.row(for: .codex).hasPartialStaleWindow)
        clock.advance(15); #expect(store.refresh(account: .codex)); await settle()
        #expect(store.row(for: .codex).previousAccount && history.samples(for: five).count == 2)
        clock.advance(15); #expect(store.refresh(account: .codex)); await settle()
        #expect(!store.row(for: .codex).previousAccount && history.samples(for: five).count == 1)
        #expect(history.samples(for: five).first?.observedAt == now.addingTimeInterval(45))
        clock.advance(15); #expect(store.refresh(account: .codex)); await settle()
        #expect(history.samples(for: five).count == 1)
    }
}


extension CodexUsageStoreTests {
    @Test("Unconfirmed identity does not reset the retained reading's age")
    func unconfirmedIdentityKeepsAge() async {
        let clock = UsageTestClock()
        let first = snapshot(account: .codex, at: clock.wallNow())
        let identified = snapshot(account: .codex, at: clock.wallNow().addingTimeInterval(60), accountID: "new")
        let script = UsageProbeScript([.codex: [.success(first), .success(identified)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        defer { store.stop() }
        store.setCodex2Enabled(false)
        store.start(scheduleTimer: false)
        #expect(await waitUntil { !store.row(for: .codex).isRefreshing })
        clock.advance(60)
        #expect(store.refresh(account: .codex))
        #expect(await waitUntil { !store.row(for: .codex).isRefreshing })
        #expect(store.row(for: .codex).previousAccount)
        #expect(store.row(for: .codex).snapshot == first)
        #expect(store.age(.codex) == 60)
    }
}

extension CodexUsageStoreTests {
    @Test("Disabling Codex 2 during a poll discards its late reply; re-enabling starts a fresh poll")
    func toggleDuringPoll() async {
        let clock = UsageTestClock()
        let old = snapshot(account: .codex2, at: clock.wallNow(), fiveHour: 90)
        let new = snapshot(account: .codex2, at: clock.wallNow(), fiveHour: 20)
        let script = UsageProbeScript([.codex2: [.wait(old), .success(new)]])
        let store = CodexUsageStore(clock: clock.monotonicNow, wallClock: clock.wallNow, probe: script.read)
        defer { store.stop() }
        store.setEnabled(false, for: .codex)
        store.start(scheduleTimer: false)
        #expect(await waitUntil { await script.callCount(.codex2) == 1 })
        store.setCodex2Enabled(false)
        await script.release(.codex2, with: old)
        store.setCodex2Enabled(true)
        #expect(await waitUntil { !store.row(for: .codex2).isRefreshing })
        #expect(store.row(for: .codex2).snapshot == new)
        #expect(await script.callCount(.codex2) == 2)
    }
}
