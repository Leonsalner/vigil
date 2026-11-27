import Foundation
import Testing
@testable import Vigil

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func thread(
    _ id: String, title: String? = nil, state: ThreadState, approvals: Int = 0, replies: Int = 0,
    muted: Bool = false, parent: String? = nil
) -> ThreadSummary {
    ThreadSummary(
        threadId: id, title: title ?? id, projectId: nil, projectTitle: "vigil", updatedAt: t0,
        snoozedUntil: muted ? t0.addingTimeInterval(3_600) : nil, isMuted: muted,
        pendingApprovalCount: approvals, pendingUserInputCount: replies, hasActionableProposedPlan: false,
        hasRunning: state == .working, runningSince: state == .working ? t0 : nil, hasUnknownTurnState: false,
        state: state, observedStateSince: t0, runtimeStatus: state == .working ? "running" : nil,
        parentThreadId: parent
    )
}

private func groups(_ threads: [ThreadSummary]) -> [ThreadGroup] { ThreadGroups.attention(threads) }

/// A healthy account whose fresh reading arrived at `at`.
private func account(
    _ ref: AccountRef, fiveHour: Double? = nil, weekly: Double? = nil, model: (String, String, Double)? = nil,
    reset: Date? = nil, at: Date = t0, nickname: String? = nil, failure: String? = nil, paused: Bool = false,
    previous: Bool = false, stale: Bool = false, retained: Bool = false, banked: BankedResets? = nil
) -> MenuBarAccountInput {
    let observed = retained ? at.addingTimeInterval(-600) : at
    var windows: [MenuBarWindowInput] = []
    if let fiveHour {
        windows.append(MenuBarWindowInput(kind: .fiveHour, window: UsageWindow(
            durationMinutes: 300, usedPercent: fiveHour, resetsAt: reset, observedAt: observed)))
    }
    if let weekly {
        windows.append(MenuBarWindowInput(kind: .weekly, window: UsageWindow(
            durationMinutes: 10_080, usedPercent: weekly, resetsAt: reset, observedAt: observed)))
    }
    if let (id, name, percent) = model {
        windows.append(MenuBarWindowInput(kind: .model(id), name: name, window: UsageWindow(
            durationMinutes: 10_080, usedPercent: percent, resetsAt: reset, observedAt: observed)))
    }
    return MenuBarAccountInput(
        account: ref, nickname: nickname, failure: failure, isPaused: paused, previousAccount: previous,
        accountStale: stale, age: 0, receivedAt: at, windows: windows, bankedResets: banked
    )
}

private struct Harness {
    var rules = NotificationRules()
    var prefs = NotificationPrefs()

    mutating func run(
        _ threads: [ThreadSummary] = [], healthy: Bool = true, accounts: [MenuBarAccountInput] = [],
        hold: KeepAwakeHold = .automatic, now: Date = t0
    ) -> (post: [VigilNotification], remove: [String]) {
        rules.evaluate(groups: groups(threads), healthy: healthy, accounts: accounts, hold: hold, prefs: prefs, now: now)
    }
}

@Suite("Notification rules")
struct NotificationRulesTests {
    // MARK: Needs you

    @Test("Needs you: silent first look, one post when a wait starts, no repeat")
    func needsYouOnce() {
        var h = Harness()
        #expect(h.run([thread("old", state: .waiting, approvals: 1)]).post.isEmpty)
        let waits = [thread("old", state: .waiting, approvals: 1), thread("new", title: "Fix it", state: .waiting, approvals: 1)]
        let first = h.run(waits)
        #expect(first.post == [VigilNotification(id: "needs-you.new", title: "Fix it", body: "vigil · 1 approval", groupID: "new")])
        #expect(h.run(waits).post.isEmpty)
    }

    @Test("Needs you: banners share the needs-you thread; other kinds have none")
    func needsYouThread() {
        var h = Harness()
        _ = h.run([])
        let posts = h.run([thread("a", state: .waiting, approvals: 1), thread("b", state: .waiting, replies: 1)]).post
        #expect(posts.map(\.threadID) == ["needs-you", "needs-you"])
        #expect(VigilNotification(id: "usage-high.codex:fiveHour", title: "t", body: "b").threadID == nil)
        #expect(VigilNotification.agentSleep(.init(.now)).threadID == nil)
    }

    @Test("Needs you: an unhealthy first look is not the first look")
    func unhealthyFirstLook() {
        var h = Harness()
        #expect(h.run([thread("a", state: .waiting, approvals: 1)], healthy: false).post.isEmpty)
        #expect(h.run([thread("a", state: .waiting, approvals: 1)]).post.isEmpty)
        #expect(h.run([thread("a", state: .waiting, approvals: 1), thread("b", state: .waiting, replies: 1)]).post.map(\.id) == ["needs-you.b"])
    }

    @Test("Needs you: resuming re-arms and removes the banner")
    func reArms() {
        var h = Harness()
        _ = h.run([])
        #expect(h.run([thread("a", state: .waiting, approvals: 1)]).post.count == 1)
        let resumed = h.run([thread("a", state: .working)])
        #expect(resumed.post.isEmpty)
        #expect(resumed.remove == ["needs-you.a"])
        #expect(h.run([thread("a", state: .waiting, replies: 1)]).post.map(\.body) == ["vigil · Needs your reply"])
    }

    @Test("Needs you: a thread that disappears or stops removes its banner")
    func removedThread() {
        var h = Harness()
        _ = h.run([])
        _ = h.run([thread("a", state: .waiting, approvals: 1), thread("b", state: .waiting, replies: 1)])
        #expect(h.run([thread("b", state: .idle)]).remove == ["needs-you.a", "needs-you.b"])
    }

    @Test("Needs you: a nested agent posts once for the top-level row with its reason")
    func nestedAgent() {
        var h = Harness()
        _ = h.run([thread("top", title: "Top", state: .idle), thread("kid", state: .working, parent: "top")])
        let result = h.run([
            thread("top", title: "Top", state: .idle),
            thread("kid", state: .idle, parent: "top"),
            thread("grandkid", state: .waiting, approvals: 1, parent: "kid"),
        ])
        #expect(result.post == [VigilNotification(id: "needs-you.top", title: "Top", body: "vigil · Agent needs approval", groupID: "top")])
    }

    @Test("Needs you: snoozed never posts; the snooze ending while still waiting posts again")
    func snoozed() {
        var h = Harness()
        _ = h.run([])
        #expect(h.run([thread("a", state: .waiting, approvals: 1, muted: true)]).post.isEmpty)
        #expect(h.run([thread("a", state: .waiting, approvals: 1)]).post.map(\.id) == ["needs-you.a"])
    }

    @Test("Needs you: an unhealthy read changes nothing")
    func unhealthy() {
        var h = Harness()
        _ = h.run([thread("a", state: .waiting, approvals: 1)])
        let gap = h.run([], healthy: false)
        #expect(gap.post.isEmpty && gap.remove.isEmpty)
        #expect(h.run([thread("a", state: .waiting, approvals: 1)]).post.isEmpty)
    }

    @Test("Needs you: setting off still counts the wait as seen")
    func settingOff() {
        var h = Harness()
        _ = h.run([])
        h.prefs.needsYou = false
        #expect(h.run([thread("a", state: .waiting, approvals: 1)]).post.isEmpty)
        h.prefs.needsYou = true
        #expect(h.run([thread("a", state: .waiting, approvals: 1)]).post.isEmpty)
    }

    // MARK: Usage

    @Test("High: crossing posts once with the documented text")
    func highOnce() {
        var h = Harness()
        let reset = t0.addingTimeInterval(2 * 3_600 + 10 * 60 + 30)
        _ = h.run(accounts: [account(.codex, fiveHour: 40, reset: reset)])
        let result = h.run(accounts: [account(.codex, fiveHour: 91, reset: reset)])
        #expect(result.post == [VigilNotification(id: "usage-high.codex:fiveHour", title: "Codex: 5-hour at 91%", body: "Resets in 2h 10m.")])
        #expect(h.run(accounts: [account(.codex, fiveHour: 93, reset: reset)]).post.isEmpty)
    }

    @Test("High: nickname and model names in titles")
    func highNames() {
        var h = Harness()
        _ = h.run(accounts: [account(.codex2, weekly: 10, nickname: "Work"), account(.claude, model: ("opus", "Opus", 10))])
        let result = h.run(accounts: [account(.codex2, weekly: 95, nickname: "Work"), account(.claude, model: ("opus", "Opus", 92))])
        #expect(result.post.map(\.title) == ["Codex · Work: Weekly at 95%", "Claude: Opus weekly at 92%"])
        #expect(result.post.map(\.id) == ["usage-high.codex2:weekly", "usage-high.claude:model:opus"])
    }

    @Test("High: the second Claude account has its own keys and title, separate from Claude")
    func highClaude2() {
        var h = Harness()
        _ = h.run(accounts: [account(.claude, fiveHour: 95), account(.claude2, fiveHour: 10, model: ("opus", "Opus", 10))])
        let result = h.run(accounts: [account(.claude, fiveHour: 96), account(.claude2, fiveHour: 91, model: ("opus", "Opus", 92))])
        #expect(result.post.map(\.id) == ["usage-high.claude2:fiveHour", "usage-high.claude2:model:opus"])
        #expect(result.post.map(\.title) == ["Claude 2: 5-hour at 91%", "Claude 2: Opus weekly at 92%"])
        #expect(NotificationRules.limitKey(.claude2, .weekly) == "claude2:weekly")
    }

    @Test("High: silent first look at the threshold, then a reset posts")
    func firstLookThenReset() {
        var h = Harness()
        let reset = t0.addingTimeInterval(600)
        #expect(h.run(accounts: [account(.codex, fiveHour: 95, reset: reset)]).post.isEmpty)
        let after = t0.addingTimeInterval(900)
        let result = h.run(accounts: [account(.codex, fiveHour: 3, reset: after.addingTimeInterval(5 * 3_600), at: after)], now: after)
        #expect(result.post == [VigilNotification(id: "usage-reset.codex:fiveHour", title: "Codex: 5-hour reset", body: "Now at 3%.")])
    }

    @Test("Reset: a tick past the reset time on the old reading is not a reset")
    func oldReadingNotReset() {
        var h = Harness()
        let reset = t0.addingTimeInterval(600)
        _ = h.run(accounts: [account(.codex, fiveHour: 95, reset: reset)])
        #expect(h.run(accounts: [account(.codex, fiveHour: 95, reset: reset)], now: t0.addingTimeInterval(900)).post.isEmpty)
    }

    @Test("Degraded accounts and retained windows never post")
    func degraded() {
        for bad in [
            account(.codex, fiveHour: 99, failure: "Failed"), account(.codex, fiveHour: 99, paused: true),
            account(.codex, fiveHour: 99, previous: true), account(.codex, fiveHour: 99, stale: true),
            account(.codex, fiveHour: 99, retained: true),
        ] {
            var h = Harness()
            _ = h.run(accounts: [account(.codex, fiveHour: 10)])
            #expect(h.run(accounts: [bad]).post.isEmpty)
        }
    }

    @Test("Dropping below without a reset keeps the window notified (NT1: once per limit per window)")
    func dropWithoutReset() {
        var h = Harness()
        let reset = t0.addingTimeInterval(3_600)
        _ = h.run(accounts: [account(.codex, fiveHour: 10, reset: reset)])
        #expect(h.run(accounts: [account(.codex, fiveHour: 91, reset: reset)]).post.count == 1)
        #expect(h.run(accounts: [account(.codex, fiveHour: 80, reset: reset)]).post.isEmpty)
        #expect(h.run(accounts: [account(.codex, fiveHour: 92, reset: reset)]).post.isEmpty)
        let later = t0.addingTimeInterval(4_000)
        let next = later.addingTimeInterval(18_000)
        #expect(h.run(accounts: [account(.codex, fiveHour: 93, reset: next, at: later)], now: later).post.map(\.id) == ["usage-high.codex:fiveHour"])
    }

    @Test("A limit with no reset time re-arms when it drops below the threshold")
    func noResetTimeRearms() {
        var h = Harness()
        _ = h.run(accounts: [account(.claude, fiveHour: 10)])
        #expect(h.run(accounts: [account(.claude, fiveHour: 91)]).post.count == 1)
        #expect(h.run(accounts: [account(.claude, fiveHour: 2)]).post.isEmpty)
        #expect(h.run(accounts: [account(.claude, fiveHour: 95)]).post.count == 1)
    }

    @Test("A reset without a prior high is silent; a reset that comes back high posts high")
    func resetCases() {
        var h = Harness()
        let reset = t0.addingTimeInterval(600)
        _ = h.run(accounts: [account(.codex, fiveHour: 50, reset: reset)])
        let later = t0.addingTimeInterval(900)
        #expect(h.run(accounts: [account(.codex, fiveHour: 2, reset: later.addingTimeInterval(18_000), at: later)], now: later).post.isEmpty)

        var high = Harness()
        _ = high.run(accounts: [account(.codex, fiveHour: 95, reset: reset)])
        let result = high.run(accounts: [account(.codex, fiveHour: 96, reset: later.addingTimeInterval(18_000), at: later)], now: later)
        #expect(result.post.map(\.id) == ["usage-high.codex:fiveHour"])
    }

    @Test("A reset that comes back high with no reset time posts high once, not on every reading")
    func resetHighWithoutResetTime() {
        var h = Harness()
        _ = h.run(accounts: [account(.codex, fiveHour: 95, reset: t0.addingTimeInterval(600))])
        let later = t0.addingTimeInterval(900)
        #expect(h.run(accounts: [account(.codex, fiveHour: 96, at: later)], now: later).post.map(\.id) == ["usage-high.codex:fiveHour"])
        let next = later.addingTimeInterval(300)
        #expect(h.run(accounts: [account(.codex, fiveHour: 97, at: next)], now: next).post.isEmpty)
    }

    @Test("Use Reset…: the reset time jumping later is a reset")
    func resetJump() {
        var h = Harness()
        let reset = t0.addingTimeInterval(3_600)
        _ = h.run(accounts: [account(.codex, weekly: 95, reset: reset)])
        let result = h.run(accounts: [account(.codex, weekly: 0, reset: reset.addingTimeInterval(7 * 86_400), at: t0.addingTimeInterval(60))])
        #expect(result.post.map(\.title) == ["Codex: Weekly reset"])
    }

    @Test("Reset setting off: no reset notice, high still cleared")
    func resetOff() {
        var h = Harness()
        h.prefs.usageReset = false
        let reset = t0.addingTimeInterval(600)
        _ = h.run(accounts: [account(.codex, fiveHour: 95, reset: reset)])
        let later = t0.addingTimeInterval(900)
        #expect(h.run(accounts: [account(.codex, fiveHour: 2, reset: later.addingTimeInterval(18_000), at: later)], now: later).post.isEmpty)
    }

    @Test("High banner is removed when its window resets, kept through dips, replaced when it comes back high")
    func highRemovedOnReset() {
        var h = Harness()
        let reset = t0.addingTimeInterval(600)
        _ = h.run(accounts: [account(.codex, fiveHour: 10, weekly: 10, reset: reset)])
        #expect(h.run(accounts: [account(.codex, fiveHour: 91, weekly: 92, reset: reset)]).post.count == 2)
        #expect(h.run(accounts: [account(.codex, fiveHour: 80, weekly: 92, reset: reset)]).remove.isEmpty)
        let later = t0.addingTimeInterval(900)
        let result = h.run(accounts: [account(.codex, fiveHour: 3, weekly: 95, reset: later.addingTimeInterval(18_000), at: later)], now: later)
        #expect(result.remove == ["usage-high.codex:fiveHour"])
        #expect(result.post.map(\.id) == ["usage-reset.codex:fiveHour", "usage-high.codex:weekly"])
    }

    @Test("High banner without a reset time is removed when the limit drops below the threshold")
    func highRemovedNoResetTime() {
        var h = Harness()
        _ = h.run(accounts: [account(.claude, fiveHour: 10)])
        _ = h.run(accounts: [account(.claude, fiveHour: 91)])
        #expect(h.run(accounts: [account(.claude, fiveHour: 2)]).remove == ["usage-high.claude:fiveHour"])
        #expect(h.run(accounts: [account(.claude, fiveHour: 3)]).remove.isEmpty)
    }

    @Test("Lowering the threshold marks limits already above it as seen; later crossings still post")
    func thresholdLowered() {
        var h = Harness()
        let reset = t0.addingTimeInterval(3_600)
        _ = h.run(accounts: [account(.codex, fiveHour: 75, weekly: 40, reset: reset)])
        h.prefs.usageThreshold = 70
        #expect(h.run(accounts: [account(.codex, fiveHour: 75, weekly: 40, reset: reset)]).post.isEmpty)
        #expect(h.run(accounts: [account(.codex, fiveHour: 80, weekly: 40, reset: reset)]).post.isEmpty)
        #expect(h.run(accounts: [account(.codex, fiveHour: 80, weekly: 72, reset: reset)]).post.map(\.id) == ["usage-high.codex:weekly"])
    }

    @Test("Raising the threshold still posts a crossing in the same look")
    func thresholdRaised() {
        var h = Harness()
        let reset = t0.addingTimeInterval(3_600)
        _ = h.run(accounts: [account(.codex, fiveHour: 50, reset: reset)])
        h.prefs.usageThreshold = 95
        #expect(h.run(accounts: [account(.codex, fiveHour: 96, reset: reset)]).post.map(\.id) == ["usage-high.codex:fiveHour"])
    }

    // MARK: Hold

    @Test("Hold: posts once at 5 min with the documented text; extension re-arms")
    func holdEnding() {
        var h = Harness()
        let end = t0.addingTimeInterval(20 * 60)
        #expect(h.run(hold: .until(end)).post.isEmpty)
        let at = end.addingTimeInterval(-4 * 60 - 40)
        let result = h.run(hold: .until(end), now: at)
        #expect(result.post.count == 1)
        #expect(result.post.first?.id == "hold-ending")
        #expect(result.post.first?.title == "Keep-awake ends in 5 min")
        #expect(result.post.first?.body == "Timed hold ends at \(end.formatted(date: .omitted, time: .shortened)). Extend it from the menu bar.")
        #expect(h.run(hold: .until(end), now: at.addingTimeInterval(30)).post.isEmpty)
        let extended = end.addingTimeInterval(15 * 60)
        #expect(h.run(hold: .until(extended), now: at.addingTimeInterval(60)).post.isEmpty)
        #expect(h.run(hold: .until(extended), now: extended.addingTimeInterval(-200)).post.map(\.title) == ["Keep-awake ends in 4 min"])
    }

    @Test("Hold: set with 5 min or less left, manual, automatic and past holds never post")
    func holdSilent() {
        var h = Harness()
        let end = t0.addingTimeInterval(3 * 60)
        #expect(h.run(hold: .until(end)).post.isEmpty)
        #expect(h.run(hold: .until(end), now: t0.addingTimeInterval(60)).post.isEmpty)
        #expect(h.run(hold: .untilDismissed).post.isEmpty)
        #expect(h.run(hold: .automatic).post.isEmpty)
        #expect(h.run(hold: .until(t0.addingTimeInterval(-10))).post.isEmpty)
    }

    // MARK: Hold ended, still awake

    @Test("Hold ended: off by default; once per end when on; silent when stale, released or already seen")
    func holdEndedAwake() {
        let memory = KeepAwakeMemory()
        let working = KeepAwakeDecision.holding(.working(count: 2), memory: memory)
        let released = KeepAwakeDecision.released(.allIdle, memory: memory)
        let ended = EndedTimedHold(start: t0.addingTimeInterval(-1_800), end: t0)
        #expect(NotificationPrefs().holdEndedAwake == false)

        var off = NotificationRules()
        #expect(off.evaluateHoldEnded(ended, decision: working, prefs: NotificationPrefs(), now: t0).isEmpty)
        // Turning the setting on later never sends the event already seen.
        #expect(off.evaluateHoldEnded(ended, decision: working, prefs: NotificationPrefs(holdEndedAwake: true), now: t0.addingTimeInterval(5)).isEmpty)

        let on = NotificationPrefs(holdEndedAwake: true)
        var rules = NotificationRules()
        let posts = rules.evaluateHoldEnded(ended, decision: working, prefs: on, now: t0.addingTimeInterval(1))
        let time = t0.formatted(date: .omitted, time: .shortened)
        #expect(posts == [VigilNotification(id: "hold-ended-awake", title: "30-min hold ended \(time) · still awake: 2 agents working",
                                            body: "Vigil lets the Mac sleep when they stop.")])
        #expect(rules.evaluateHoldEnded(ended, decision: working, prefs: on, now: t0.addingTimeInterval(2)).isEmpty)

        let grace = KeepAwakeDecision.holding(.stopGrace(until: t0.addingTimeInterval(240), waiting: false), memory: memory)
        var graceRules = NotificationRules()
        #expect(graceRules.evaluateHoldEnded(ended, decision: grace, prefs: on, now: t0).map(\.title)
            == ["30-min hold ended \(time) · still awake: agents stopped, 4m left"])

        var stale = NotificationRules()
        #expect(stale.evaluateHoldEnded(ended, decision: working, prefs: on, now: t0.addingTimeInterval(60)).isEmpty)
        var none = NotificationRules()
        #expect(none.evaluateHoldEnded(ended, decision: released, prefs: on, now: t0).isEmpty)
        #expect(none.evaluateHoldEnded(nil, decision: working, prefs: on, now: t0).isEmpty)
    }

    @Test("Hold ended with a pending hold-end sleep (PS1a): the body says so, conditionally")
    func holdEndedSleepPending() {
        let working = KeepAwakeDecision.holding(.working(count: 2), memory: KeepAwakeMemory())
        let ended = EndedTimedHold(start: t0.addingTimeInterval(-1_800), end: t0)
        var rules = NotificationRules()
        let posts = rules.evaluateHoldEnded(ended, decision: working, prefs: NotificationPrefs(holdEndedAwake: true),
                                            now: t0.addingTimeInterval(1), sleepPending: true)
        #expect(posts.map(\.body) == ["When they finish, the Mac sleeps if you’re still away."])
    }

    // MARK: Banked expiry

    private func banked(_ expiries: [Date]) -> BankedResets {
        BankedResets(count: expiries.count, available: expiries.map { BankedReset(expiry: $0, id: "credit-secret") })
    }

    @Test("Expiry: off → nothing and nothing marked; on inside 24 h → one post without the credit id")
    func expiry() {
        var h = Harness()
        let expiry = t0.addingTimeInterval(23 * 3_600 + 600)
        let codex2 = account(.codex2, banked: banked([expiry, t0.addingTimeInterval(3 * 86_400)]))
        #expect(h.run(accounts: [codex2]).post.isEmpty)
        #expect(h.rules.notifiedExpiries.isEmpty)
        h.prefs.resetExpiry = true
        let result = h.run(accounts: [codex2])
        let epoch = Int(expiry.timeIntervalSince1970)
        #expect(result.post == [VigilNotification(
            id: "reset-expiry.codex2.\(epoch)", title: "Codex 2: banked reset expires in 23h",
            body: "Expires \(NotificationRules.expiryDate(expiry)). Use it from the panel.")])
        #expect(h.rules.notifiedExpiries == ["codex2:\(epoch)"])
        #expect(!result.post.contains { $0.id.contains("credit") || $0.title.contains("credit") || $0.body.contains("credit") })
        #expect(h.run(accounts: [codex2]).post.isEmpty)

        var relaunched = Harness(rules: NotificationRules(notifiedExpiries: h.rules.notifiedExpiries), prefs: h.prefs)
        #expect(relaunched.run(accounts: [codex2]).post.isEmpty)
        _ = relaunched.run(accounts: [codex2], now: expiry.addingTimeInterval(1))
        #expect(relaunched.rules.notifiedExpiries.isEmpty)
    }

    @Test("Expiry: the banner date is short, with no full weekday or time zone")
    func expiryDateShort() {
        let date = NotificationRules.expiryDate(
            t0, locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "UTC")!)
        #expect(date == "Fri 15 Jan at 08:00")
    }

    @Test("Expiry: a degraded account is skipped")
    func expiryDegraded() {
        var h = Harness()
        h.prefs.resetExpiry = true
        let stale = account(.codex, stale: true, banked: banked([t0.addingTimeInterval(3_600)]))
        #expect(h.run(accounts: [stale]).post.isEmpty)
    }
}

extension NotificationRulesTests {
    @Test("Devin weekly notifies high and reset only for current readings")
    func devinWeekly() {
        var h = Harness()
        let reset = t0.addingTimeInterval(3_600)
        #expect(h.run(accounts: [account(.devin, weekly: 40, reset: reset)]).post.isEmpty)
        let high = h.run(accounts: [account(.devin, weekly: 92, reset: reset)])
        #expect(high.post.map(\.id) == ["usage-high.devin:weekly"])
        #expect(high.post.map(\.title) == ["Devin: Weekly at 92%"])
        let after = reset.addingTimeInterval(60)
        let renewed = h.run(accounts: [account(.devin, weekly: 5, reset: after.addingTimeInterval(7 * 86_400), at: after)], now: after)
        #expect(renewed.post.map(\.id) == ["usage-reset.devin:weekly"])

        // A last-known reading (over an hour old, or with a read error) never posts.
        for bad in [account(.devin, weekly: 99, reset: reset, stale: true), account(.devin, weekly: 99, reset: reset, failure: "Devin usage format not recognized")] {
            var quiet = Harness()
            _ = quiet.run(accounts: [account(.devin, weekly: 10, reset: reset)])
            #expect(quiet.run(accounts: [bad]).post.isEmpty)
        }
    }
}
