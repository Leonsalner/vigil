import Foundation
import Testing
@testable import Vigil

private let bugHuntNow = Date(timeIntervalSince1970: 1_800_000_000)

private func usageAccount(_ percent: Double, reset: Date?, at: Date = bugHuntNow) -> MenuBarAccountInput {
    MenuBarAccountInput(account: .codex, receivedAt: at, windows: [
        MenuBarWindowInput(kind: .fiveHour, window: UsageWindow(
            durationMinutes: 300, usedPercent: percent, resetsAt: reset, observedAt: at
        )),
    ])
}

private struct UsageHarness {
    var rules = NotificationRules()
    var prefs = NotificationPrefs()

    mutating func run(_ account: MenuBarAccountInput, now: Date = bugHuntNow) -> [VigilNotification] {
        rules.evaluate(groups: [], healthy: true, accounts: [account], hold: .automatic, prefs: prefs, now: now).post
    }
}

@MainActor
private final class OrderedPermissionClient: NotificationClient {
    var onClick: ((String?) -> Void)?
    var calls = 0
    var authorizationRequests = 0
    private var pending: [Int: CheckedContinuation<NotificationPermission, Never>] = [:]
    private var observers: [(Int, CheckedContinuation<Void, Never>)] = []

    func post(_ notification: VigilNotification) {}
    func removeDelivered(_ ids: [String]) {}
    func requestAuthorization() async { authorizationRequests += 1 }
    func status() async -> NotificationPermission {
        calls += 1
        let call = calls
        if call == 1 {
            resumeObservers()
            return .notAllowedYet
        }
        return await withCheckedContinuation { continuation in
            pending[call] = continuation
            resumeObservers()
        }
    }
    private func resumeObservers() {
        let ready = observers.filter { $0.0 <= calls }
        observers.removeAll { $0.0 <= calls }
        ready.forEach { $0.1.resume() }
    }
    func waitForCalls(_ count: Int) async {
        if calls >= count { return }
        await withCheckedContinuation { observers.append((count, $0)) }
    }
    func finish(_ call: Int, _ permission: NotificationPermission) {
        pending.removeValue(forKey: call)?.resume(returning: permission)
    }
}

@Suite("Bug hunt: notification edge cases")
struct BugHuntNotificationTests {
    @Test("An expired reset timestamp must not re-post the same high reading on every tick")
    func expiredResetDoesNotRepeat() {
        var h = UsageHarness()
        let reset = bugHuntNow.addingTimeInterval(60)
        #expect(h.run(usageAccount(95, reset: reset)).isEmpty)
        let later = bugHuntNow.addingTimeInterval(120)
        let reading = usageAccount(96, reset: reset, at: later)
        #expect(h.run(reading, now: later).isEmpty)
        #expect(h.run(reading, now: later.addingTimeInterval(30)).isEmpty)
        #expect(h.run(reading, now: later.addingTimeInterval(60)).isEmpty)
        // A new reset time is tracked again, so the next real reset still notifies.
        let next = later.addingTimeInterval(90)
        let nextReset = next.addingTimeInterval(18_000)
        #expect(h.run(usageAccount(97, reset: nextReset, at: next), now: next).isEmpty)
        let after = nextReset.addingTimeInterval(60)
        #expect(h.run(usageAccount(3, reset: after.addingTimeInterval(18_000), at: after), now: after).map(\.id)
            == ["usage-reset.codex:fiveHour"])
    }

    @Test("A high reading that still carries the passed reset time is the same window, not a new high")
    func passedResetTimeIsSameWindow() {
        var h = UsageHarness()
        let reset = bugHuntNow.addingTimeInterval(-60)
        for step in 0..<3 {
            let at = bugHuntNow.addingTimeInterval(Double(step) * 30)
            #expect(h.run(usageAccount(95, reset: reset, at: at), now: at).isEmpty)
        }
    }

    @Test("A correction below the threshold must not notify twice in one reset window")
    func thresholdDipDoesNotRearmSameWindow() {
        var h = UsageHarness()
        let reset = bugHuntNow.addingTimeInterval(3_600)
        _ = h.run(usageAccount(89, reset: reset))
        #expect(h.run(usageAccount(90, reset: reset)).count == 1)
        #expect(h.run(usageAccount(89, reset: reset)).isEmpty)
        #expect(h.run(usageAccount(90, reset: reset)).isEmpty)
    }

    @Test("A below-threshold correction must not forget that the window had reached high")
    func resetAfterThresholdDip() {
        var h = UsageHarness()
        let reset = bugHuntNow.addingTimeInterval(60)
        _ = h.run(usageAccount(95, reset: reset))
        #expect(h.run(usageAccount(89, reset: reset)).isEmpty)
        let later = bugHuntNow.addingTimeInterval(120)
        #expect(h.run(usageAccount(1, reset: later.addingTimeInterval(18_000), at: later), now: later).map(\.id)
            == ["usage-reset.codex:fiveHour"])
    }

    @Test("Threshold comparisons are inclusive, invalid percentages stay silent", arguments: NotificationPrefs.availableThresholds)
    func thresholdEdges(_ threshold: Int) {
        var h = UsageHarness(prefs: NotificationPrefs(usageThreshold: threshold))
        let reset = bugHuntNow.addingTimeInterval(3_600)
        #expect(h.run(usageAccount(0, reset: reset)).isEmpty)
        for percent in [Double.nan, .infinity, -.infinity, -1, 75].filter({ !$0.isFinite || $0 < 0 || $0 < Double(threshold) }) {
            #expect(h.run(usageAccount(percent, reset: reset)).isEmpty)
        }
        #expect(h.run(usageAccount(Double(threshold).nextDown, reset: reset)).isEmpty)
        #expect(h.run(usageAccount(Double(threshold), reset: reset)).map(\.id) == ["usage-high.codex:fiveHour"])
        #expect(h.run(usageAccount(100, reset: reset)).isEmpty)
    }

    @Test("A reset jump must be strictly greater than ten minutes")
    func resetJumpBoundary() {
        let reset = bugHuntNow.addingTimeInterval(3_600)
        let atBoundary = UsageWindow(durationMinutes: 300, usedPercent: 1,
                                     resetsAt: reset.addingTimeInterval(600), observedAt: bugHuntNow)
        let beyond = UsageWindow(durationMinutes: 300, usedPercent: 1,
                                 resetsAt: reset.addingTimeInterval(601), observedAt: bugHuntNow)
        #expect(!NotificationRules.didReset(from: reset, to: atBoundary))
        #expect(NotificationRules.didReset(from: reset, to: beyond))
    }

    @Test("Crossings seen with high alerts off are not replayed when enabled")
    func disabledHighCountsAsSeen() {
        var h = UsageHarness(prefs: NotificationPrefs(usageHigh: false))
        let reset = bugHuntNow.addingTimeInterval(3_600)
        _ = h.run(usageAccount(0, reset: reset))
        #expect(h.run(usageAccount(90, reset: reset)).isEmpty)
        h.prefs.usageHigh = true
        #expect(h.run(usageAccount(95, reset: reset)).isEmpty)
    }

    @Test("Provider incident flapping emits exactly one banner per normal/incident transition")
    func incidentFlapping() {
        var rules = ProviderIncidentRules()
        let states: [StatusSeverity] = [.operational, .degraded, .partialOutage, .unknown, .maintenance,
                                        .majorOutage, .operational, .operational, .degraded, .operational]
        var posts: [VigilNotification] = []
        for state in states {
            let snapshot = ProviderStatusSnapshot(reading: ProviderStatusReading(severity: state), since: nil, checkedAt: bugHuntNow)
            posts += rules.evaluate([.openAI: snapshot], enabled: [.openAI], notify: true)
        }
        #expect(posts.map(\.title) == ["Codex: degraded", "Codex back to normal", "Codex: degraded", "Codex back to normal"])
        #expect(Set(posts.map(\.id)) == ["provider-incident.openai"])
        _ = rules.evaluate([:], enabled: [], notify: true)
        let outage = ProviderStatusSnapshot(reading: ProviderStatusReading(severity: .majorOutage), since: nil, checkedAt: bugHuntNow)
        #expect(rules.evaluate([.openAI: outage], enabled: [.openAI], notify: true).isEmpty)
    }

    @MainActor
    @Test("An older permission response must not overwrite a newer permission refresh")
    func permissionRefreshOrdering() async {
        let client = OrderedPermissionClient()
        let access = NotificationAccess(client: client, observesActivation: false)
        await client.waitForCalls(1)
        let older = Task { await access.refreshNow() }
        await client.waitForCalls(2)
        let newer = Task { await access.refreshNow() }
        await client.waitForCalls(3)
        client.finish(3, .allowed)
        await newer.value
        #expect(access.permission == .allowed)
        client.finish(2, .offInSystemSettings)
        await older.value
        #expect(client.authorizationRequests == 0)
        #expect(access.permission == .allowed)
    }
}
