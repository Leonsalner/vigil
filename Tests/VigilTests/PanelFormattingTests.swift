import Foundation
import Testing
@testable import Vigil

private func summary(
    _ id: String, _ state: ThreadState, runtime: String? = "running", since: Date,
    approvals: Int = 0, input: Int = 0, plan: Bool = false, muted: Bool = false
) -> ThreadSummary {
    ThreadSummary(
        threadId: id, title: "Thread \(id)", projectId: "vigil", projectTitle: "vigil",
        updatedAt: since, snoozedUntil: nil, isMuted: muted,
        pendingApprovalCount: approvals, pendingUserInputCount: input, hasActionableProposedPlan: plan,
        hasRunning: state == .working, runningSince: state == .working ? since : nil,
        hasUnknownTurnState: false, state: state, observedStateSince: since,
        runtimeStatus: state == .working ? runtime : nil
    )
}

@Suite("Panel formatting")
struct PanelFormattingTests {
    @Test("T3 age uses seconds then whole minutes and clamps a future date", arguments: [0, 1, 59, 60, 119, 120, -10])
    func t3Age(seconds: Int) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let date = now.addingTimeInterval(-Double(seconds))
        let expected = seconds < 60 ? "\(max(0, seconds))s" : "\(seconds / 60)m"
        let healthy = PanelHeadline.make(threads: [], health: .ok(at: date), readProblem: nil, hasUsageSource: true, now: now)
        #expect(healthy.detail == "No active agents · T3 updated \(expected) ago")
        let stale = PanelHeadline.make(threads: [], health: .stale(lastGood: date, error: "locked"), readProblem: .unreadable, hasUsageSource: true, now: now)
        #expect(stale.detail == "locked · last good \(expected) ago")
        let unavailable = PanelHeadline.make(threads: [], health: .unavailable(error: "locked"), readProblem: .unreadable, hasUsageSource: true, now: now)
        #expect(unavailable.detail == "locked")
    }

    @Test("Bar level thresholds: blue below 75, orange from 75, red from 90; spoken percent is exact")
    func barThresholds() {
        #expect(UsageLevel(percent: 74.9) == .normal)
        #expect(UsageLevel(percent: 75) == .high)
        #expect(UsageLevel(percent: 89.9) == .high)
        #expect(UsageLevel(percent: 90) == .critical)
        #expect(UsageLevel(percent: 140) == .critical)
        #expect(UsageFormat.percent(74.9) == "75%")
        #expect(UsageFormat.spokenPercent(74.9) == "74.9 percent used")
        #expect(UsageFormat.spokenPercent(90) == "90 percent used")
    }

    @Test("A window with no reset and nothing used reads Not started; any use without a reset stays unknown")
    func notStartedReset() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(UsageFormat.reset(nil, used: 0, now: now) == "Not started")
        #expect(UsageFormat.spokenReset(nil, used: 0, now: now) == "not started")
        #expect(UsageFormat.resetHelp(nil, used: 0) == "Starts with your next use")
        #expect(UsageFormat.reset(nil, used: 0.4, now: now) == "Reset time unknown")
        #expect(UsageFormat.spokenReset(nil, used: 0.4, now: now) == "reset time unknown")
        #expect(UsageFormat.resetHelp(nil, used: 0.4) == "Reset time unknown")
        let soon = now.addingTimeInterval(2 * 3_600 + 5 * 60)
        #expect(UsageFormat.reset(soon, used: 0, now: now) == "Resets in 2h 5m")
        #expect(UsageFormat.resetHelp(soon, used: 0) == "Resets \(UsageFormat.detail(soon))")
    }

    @Test("A 0% window whose reset slides with each reading is Not started; use or a mid-window reset is unchanged")
    func slidingResetNotStarted() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func window(_ used: Double, reset: TimeInterval, minutes: Int = 300) -> UsageWindow {
            UsageWindow(durationMinutes: minutes, usedPercent: used, resetsAt: now.addingTimeInterval(reset), observedAt: now)
        }
        let fresh = window(0, reset: 300 * 60 + 30)
        #expect(fresh.isNotStarted)
        #expect(UsageFormat.reset(fresh, now: now) == "Not started")
        #expect(UsageFormat.spokenReset(fresh, now: now) == "not started")
        #expect(UsageFormat.resetHelp(fresh) == "Starts with your next use")
        #expect(window(0, reset: 10_080 * 60, minutes: 10_080).isNotStarted)
        #expect(UsageWindow(durationMinutes: 300, usedPercent: 0, resetsAt: nil, observedAt: now).isNotStarted)
        let used = window(1, reset: 300 * 60)
        #expect(!used.isNotStarted)
        #expect(UsageFormat.reset(used, now: now) == "Resets in 5h 0m")
        let midWindow = window(0, reset: 2 * 3_600)
        #expect(!midWindow.isNotStarted)
        #expect(UsageFormat.reset(midWindow, now: now) == "Resets in 2h 0m")
        #expect(!window(0, reset: 300 * 60 + 180).isNotStarted)
    }

    @Test("Headline: waiting first, then working, unknown, then All quiet")
    func headlinePriority() {
        let now = Date()
        let ok = ReadHealth.ok(at: now)
        let waiting = [summary("1", .waiting, since: now, approvals: 1), summary("2", .waiting, since: now, input: 1),
                       summary("3", .working, since: now), summary("4", .unknown(reason: "x"), since: now)]
        let needs = PanelHeadline.make(threads: waiting, health: ok, readProblem: nil, hasUsageSource: true)
        #expect(needs.title == "2 agents need you")
        #expect(needs.count == 2)
        #expect(needs.tint == .needsYou)
        #expect(needs.detail?.hasPrefix("1 working · 1 unknown · T3 updated ") == true)

        let one = PanelHeadline.make(threads: [summary("1", .waiting, since: now, approvals: 1)], health: ok, readProblem: nil, hasUsageSource: true)
        #expect(one.title == "1 agent needs you")

        let working = PanelHeadline.make(threads: [summary("3", .working, since: now)], health: ok, readProblem: nil, hasUsageSource: true)
        #expect(working.title == "1 agent working")
        #expect(working.count == 1)
        #expect(working.tint == .neutral)

        let unknown = PanelHeadline.make(threads: [summary("4", .unknown(reason: "x"), since: now)], health: ok, readProblem: nil, hasUsageSource: true)
        #expect(unknown.title == "1 agent unknown")

        // Snoozed and idle threads do not count; healthy zero attention is All quiet, not a failure.
        let quiet = PanelHeadline.make(threads: [summary("5", .idle, since: now), summary("6", .waiting, since: now, approvals: 1, muted: true)],
                                       health: ok, readProblem: nil, hasUsageSource: false)
        #expect(quiet.kind == .allQuiet)
        #expect(quiet.detail?.hasPrefix("No active agents · T3 updated ") == true)
    }

    @Test("Headline: typed T3 missing vs unreadable, first launch and last-good time")
    func headlineFailures() {
        let lastGood = Date(timeIntervalSince1970: 1_800_000_000)
        let stale = ReadHealth.stale(lastGood: lastGood, error: "database is locked")
        let unreadable = PanelHeadline.make(threads: [], health: stale, readProblem: .unreadable, hasUsageSource: true)
        #expect(unreadable.kind == .unreadable)
        #expect(unreadable.title == "Can’t read T3")
        #expect(unreadable.tint == .failure)
        #expect(unreadable.detail?.hasPrefix("database is locked · last good ") == true)

        let removed = PanelHeadline.make(threads: [], health: stale, readProblem: .notFound, hasUsageSource: false)
        #expect(removed.kind == .notFound)

        let missing = ReadHealth.unavailable(error: "Database file not found")
        #expect(PanelHeadline.make(threads: [], health: missing, readProblem: .notFound, hasUsageSource: true).title == "T3 not found")
        #expect(PanelHeadline.make(threads: [], health: missing, readProblem: .notFound, hasUsageSource: false).kind == .gettingStarted)
        #expect(PanelHeadline.make(threads: [], health: missing, readProblem: .unreadable, hasUsageSource: false).kind == .unreadable)
        #expect(PanelHeadline.make(threads: [], health: .unavailable(error: "Initializing..."), readProblem: nil, hasUsageSource: false).kind == .reading)
    }

    @Test("Awake line copy follows the structured decision; failure is never shown as success")
    func awakeLine() {
        let now = Date()
        let memory = KeepAwakeMemory()
        func text(_ decision: KeepAwakeDecision, failed: Bool = false) -> String {
            AwakeLine.text(decision: decision, failed: failed, now: now)
        }
        #expect(text(.holding(.working(count: 2), memory: memory)) == "Keeping Mac awake")
        #expect(text(.holding(.working(count: 2), memory: memory), failed: true) == "Couldn’t keep Mac awake")
        #expect(text(.holding(.manual, memory: memory)) == "Keeping Mac awake · until you stop")
        #expect(text(.holding(.timed(until: now.addingTimeInterval(3_600)), memory: memory)) == "Keeping Mac awake · 60m left")
        #expect(text(.holding(.stopGrace(until: now.addingTimeInterval(61), waiting: true), memory: memory)) == "Keeping Mac awake · waiting on you, 2m left")
        #expect(text(.holding(.unknownRetry(until: now.addingTimeInterval(540)), memory: memory)) == "Keeping Mac awake · tracking lost, 9m left")
        #expect(text(.released(.allIdle, memory: memory)) == "Sleep allowed")
        #expect(text(.released(.batteryCutoff(percent: 15), memory: memory)) == "Mac can sleep · battery 15%")
        #expect(text(.released(.stopGraceExpired, memory: memory)) == "Sleep allowed · grace ended")
    }

    @Test("Timed row keeps countdown during cutoff and never claims success after assertion failure")
    func timedAwakeLine() {
        let now = Date()
        let hold = KeepAwakeHold.until(now.addingTimeInterval(61))
        let memory = KeepAwakeMemory()
        let awake = KeepAwakeDecision.holding(.timed(until: now.addingTimeInterval(61)), memory: memory)
        let paused = KeepAwakeDecision.released(.holdPausedByCutoff(percent: 10), memory: memory)
        #expect(AwakeLine.text(decision: awake, failed: false, now: now, hold: hold) == "Awake · 2m left")
        #expect(AwakeLine.text(decision: paused, failed: false, now: now, hold: hold) == "Hold paused · 2m left")
        #expect(AwakeLine.text(decision: awake, failed: true, now: now, hold: hold) == "Hold failed · 2m left")
        #expect(AwakeLine.left(now, now) == "ending")
    }

    @Test("Keep-awake notes: hold ended while holding, other apps only when released, failure in orange")
    func keepAwakeNotes() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let memory = KeepAwakeMemory()
        let working = KeepAwakeDecision.holding(.working(count: 2), memory: memory)
        let released = KeepAwakeDecision.released(.allIdle, memory: memory)
        let ended = EndedTimedHold(start: now.addingTimeInterval(-1_800), end: now)
        let time = now.formatted(date: .omitted, time: .shortened)
        #expect(KeepAwakeNotes.lines(ended: ended, decision: working, blockers: ["Claude"], sleepFailure: nil, now: now)
            == [.init(text: "30-min hold ended \(time) · still awake: 2 agents working", warning: false)])
        #expect(KeepAwakeNotes.lines(ended: nil, decision: working, blockers: ["Claude"], sleepFailure: nil, now: now).isEmpty)
        #expect(KeepAwakeNotes.lines(ended: nil, decision: released, blockers: ["Claude", "Siri AI"], sleepFailure: 7, now: now)
            == [.init(text: "Also keeping awake: Claude +1", warning: false, blockers: true),
                .init(text: "Couldn’t put the Mac to sleep (IOKit error 7)", warning: true)])
        #expect(KeepAwakeNotes.lines(ended: nil, decision: released, blockers: [], sleepFailure: nil, now: now).isEmpty)
    }

    @Test("The awake hint names release sleep only while it applies; a refused request shows its code")
    func releaseSleepCopy() {
        #expect(AwakeLine.hint(releaseSleep: false) == "Other apps may hold their own assertions; releasing Vigil does not force sleep.")
        #expect(AwakeLine.hint(releaseSleep: true) == "With the lid closed, Vigil puts the Mac to sleep when it lets go. Other apps may still keep it awake while the lid is open.")
        #expect(AwakeLine.hint(releaseSleep: false, afterWorkSleep: true) == "When agents finish and the screen is off, Vigil puts the Mac to sleep.")
        #expect(AwakeLine.hint(releaseSleep: true, afterWorkSleep: true) == "With the lid closed, Vigil puts the Mac to sleep when it lets go. With it open, it does so once agents finish and the screen is off.")
        #expect(AwakeLine.sleepFailure(-536870207) == "Couldn’t put the Mac to sleep (IOKit error -536870207)")
    }

    @Test("Thread rows name state in words and never show unconfirmed work as confirmed")
    func threadRows() {
        let now = Date()
        let since = now.addingTimeInterval(-3 * 60)
        let waiting = ThreadRowText(summary("1", .waiting, since: since, approvals: 2, input: 1), now: now)
        #expect(waiting.symbol == "exclamationmark.circle.fill")
        #expect(waiting.secondary == "vigil · 2 approvals, Needs your reply")
        #expect(waiting.age == "seen 3m")
        #expect(waiting.spokenAge == "waiting 3m")

        let working = ThreadRowText(summary("2", .working, since: since), now: now)
        #expect(working.symbol == "bolt.fill")
        #expect(working.secondary == "vigil · Working")
        #expect(working.age == "3m")

        let unconfirmed = ThreadRowText(summary("3", .working, runtime: nil, since: since), now: now)
        #expect(unconfirmed.symbol == "diamond")
        #expect(unconfirmed.secondary == "vigil · Working unconfirmed: session unavailable")
        #expect(unconfirmed.age == nil)
        #expect(ThreadRowText(summary("4", .working, runtime: "stopped", since: since), now: now).secondary.hasSuffix("session stopped"))

        let unknown = ThreadRowText(summary("5", .unknown(reason: "unrecognised turn state: paused"), since: since), now: now)
        #expect(unknown.symbol == "questionmark.circle")
        #expect(unknown.secondary == "vigil · Unknown: paused")
    }
}
