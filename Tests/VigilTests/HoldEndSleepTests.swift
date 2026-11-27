import Foundation
import Testing
@testable import Vigil
import VigilCLICore

/// PS1a (hold-end sleep) against fake sensors, clocks and sleep; nothing ever sleeps.
@MainActor
@Suite("Hold-end sleep (PS1a): rule and intent")
struct HoldEndSleepRuleTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func fake() -> FakeReleaseSleep {
        let f = FakeReleaseSleep()
        f.lidClosed = false
        return f
    }

    /// One PS1/PS1a evaluation `offset` seconds after `now`. PS1's own toggle defaults off here.
    func tick(_ f: FakeReleaseSleep, at offset: TimeInterval, enabled: Bool = false, finished: Bool = false,
              holding: Bool = false, work: Bool = false, fresh: Bool = true, blocker: String? = nil,
              ended: Bool = false, decisionHolds: Bool = false) {
        f.uptime = offset
        f.controller.evaluateAfterWork(
            enabled: enabled, finishedRelease: finished, holding: holding, confirmedWork: work, freshRead: fresh,
            readbackOff: true, threadBlocker: blocker, holdEnded: ended, decisionHolds: decisionHolds,
            now: now.addingTimeInterval(offset))
    }

    func armed(_ f: FakeReleaseSleep) -> Bool {
        if case .armed = f.controller.afterWork.state { true } else { false }
    }

    @Test("A released hold end arms with PS1 off when the user is away, then requests once on a fresh read")
    func armsWithPS1Off() {
        let f = fake()
        tick(f, at: 0, ended: true)
        #expect(armed(f) && f.controller.afterWork.sources == [.holdEnd] && !f.controller.holdEnd.isPending)
        tick(f, at: 1)
        #expect(f.sleeps == 1 && f.controller.afterWork.state == .done && f.controller.afterWork.sources.isEmpty)
        for offset in 2...5 { tick(f, at: TimeInterval(offset)) }
        #expect(f.sleeps == 1)
    }

    @Test("Active at expiry creates nothing: no trigger, no pending; later away plus a finished release never sleeps")
    func activeAtExpiry() {
        let immediate = fake()
        immediate.idle = 30
        tick(immediate, at: 0, ended: true)
        #expect(!armed(immediate) && !immediate.controller.holdEnd.isPending)

        let working = fake()
        working.idle = 30
        tick(working, at: 0, holding: true, ended: true, decisionHolds: true)
        #expect(!working.controller.holdEnd.isPending)
        working.idle = 900
        tick(working, at: 300, holding: true, decisionHolds: true)
        tick(working, at: 400, finished: true)
        for offset in 401...405 { tick(working, at: TimeInterval(offset)) }
        #expect(!armed(working) && working.sleeps == 0)
    }

    @Test("Agents still working at expiry: pending, then the finished release arms once")
    func pendingThenFinished() {
        let f = fake()
        tick(f, at: 0, holding: true, ended: true, decisionHolds: true)
        #expect(f.controller.holdEnd.phase == .awaitingFinish(since: 0))
        for offset in 1...5 { tick(f, at: TimeInterval(offset), holding: true, decisionHolds: true) }
        #expect(f.controller.holdEnd.isPending && !armed(f))
        tick(f, at: 6, finished: true)
        #expect(armed(f) && f.controller.afterWork.sources == [.holdEnd] && !f.controller.holdEnd.isPending)
        tick(f, at: 7)
        #expect(f.sleeps == 1)
        tick(f, at: 8, holding: true, decisionHolds: true)
        tick(f, at: 9, finished: true)
        tick(f, at: 10)
        #expect(f.sleeps == 1, "the pending intent was used up")
    }

    @Test("Pending drops on another release, on input since the expiry, or on new work after the release")
    func pendingDrops() {
        let other = fake()
        tick(other, at: 0, holding: true, ended: true, decisionHolds: true)
        tick(other, at: 1)  // released without finishing (cutoff, lost tracking)
        #expect(!other.controller.holdEnd.isPending && !armed(other))

        let input = fake()
        tick(input, at: 0, holding: true, ended: true, decisionHolds: true)
        input.idle = 59
        tick(input, at: 60, holding: true, decisionHolds: true)
        #expect(!input.controller.holdEnd.isPending)
        input.idle = 900
        tick(input, at: 61, finished: true)
        #expect(!armed(input))

        let work = fake()
        tick(work, at: 0, holding: true, ended: true)  // released, Vigil's assertion lingers
        tick(work, at: 1, holding: true, work: true)
        #expect(!work.controller.holdEnd.isPending)
    }

    @Test("Pending drops when new work starts during the stop grace; work already running at expiry keeps it")
    func newWorkDuringGrace() {
        // Expiry during the grace, then new work before Automatic releases.
        let grace = fake()
        tick(grace, at: 0, holding: true, ended: true, decisionHolds: true)
        #expect(grace.controller.holdEnd.isPending)
        tick(grace, at: 10, holding: true, work: true, decisionHolds: true)
        #expect(!grace.controller.holdEnd.isPending)
        tick(grace, at: 100, finished: true)
        tick(grace, at: 101)
        #expect(!armed(grace) && grace.sleeps == 0)

        // Working at expiry, finished into the grace, then new work.
        let again = fake()
        tick(again, at: 0, holding: true, work: true, ended: true, decisionHolds: true)
        tick(again, at: 5, holding: true, work: true, decisionHolds: true)
        #expect(again.controller.holdEnd.isPending)
        tick(again, at: 10, holding: true, decisionHolds: true)
        tick(again, at: 20, holding: true, work: true, decisionHolds: true)
        #expect(!again.controller.holdEnd.isPending)

        // Working through to the finished release still arms.
        let through = fake()
        tick(through, at: 0, holding: true, work: true, ended: true, decisionHolds: true)
        tick(through, at: 5, holding: true, work: true, decisionHolds: true)
        tick(through, at: 10, holding: true, decisionHolds: true)
        tick(through, at: 70, finished: true)
        #expect(armed(through))
    }

    @Test("A failed assertion release keeps the eligible expiry until the assertion actually releases")
    func lingeringAssertion() {
        let f = fake()
        tick(f, at: 0, holding: true, ended: true)
        #expect(f.controller.holdEnd.phase == .awaitingRelease(since: 0) && !armed(f))
        tick(f, at: 1, holding: true)
        #expect(f.controller.holdEnd.isPending)
        tick(f, at: 2)
        #expect(armed(f))
        tick(f, at: 3)
        #expect(f.sleeps == 1)

        // The same after a finished release that still holds the assertion.
        let g = fake()
        tick(g, at: 0, holding: true, ended: true, decisionHolds: true)
        tick(g, at: 1, finished: true, holding: true)
        #expect(g.controller.holdEnd.phase == .awaitingRelease(since: 0))
        tick(g, at: 2)
        tick(g, at: 3)
        #expect(g.sleeps == 1)
    }

    @Test(".done, then a timed hold the battery cutoff kept from holding, then its expiry: arms, one request per release")
    func doneThenCutoffHoldExpiry() {
        let f = fake()
        tick(f, at: 0, enabled: true, finished: true)
        tick(f, at: 1, enabled: true)
        #expect(f.sleeps == 1 && f.controller.afterWork.state == .done)
        // The cutoff suppresses the hold, so nothing holds and the release never changes.
        tick(f, at: 100, enabled: true, ended: true)
        #expect(armed(f), "the .done preamble recognises the hold end")
        tick(f, at: 101, enabled: true)
        #expect(f.sleeps == 1 && f.controller.afterWork.state == .done)

        // After a hold, the next release may request again.
        tick(f, at: 200, enabled: true, holding: true)
        tick(f, at: 300, enabled: true, ended: true)
        tick(f, at: 301, enabled: true)
        #expect(f.sleeps == 2)
    }

    @Test("Both sources arm together; either setting off alone keeps it armed, both cancel, in either order")
    func sources() {
        for psFirst in [true, false] {
            let f = fake()
            f.displaysAsleep = false  // keep it waiting
            tick(f, at: 0, enabled: true, finished: true, ended: true)
            #expect(f.controller.afterWork.sources == [.finishedWork, .holdEnd])
            if psFirst {
                tick(f, at: 1, enabled: false)
                #expect(armed(f) && f.controller.afterWork.sources == [.holdEnd])
                f.controller.cancelHoldEndSleep("setting off")
            } else {
                f.controller.cancelHoldEndSleep("setting off")
                tick(f, at: 1, enabled: true)
                #expect(armed(f) && f.controller.afterWork.sources == [.finishedWork])
                tick(f, at: 2, enabled: false)
            }
            #expect(f.controller.afterWork.state == .idle && f.controller.afterWork.sources.isEmpty)
            f.displaysAsleep = true
            for offset in 3...6 { tick(f, at: TimeInterval(offset), enabled: true) }
            #expect(f.sleeps == 0, "toggling back on resurrects nothing (PS1 first: \(psFirst))")
        }

        // A single source: the other setting turning off never cancels it.
        let ps1 = fake()
        ps1.displaysAsleep = false
        tick(ps1, at: 0, enabled: true, finished: true)
        ps1.controller.cancelHoldEndSleep("setting off")
        #expect(armed(ps1) && ps1.controller.afterWork.sources == [.finishedWork])
        let hold = fake()
        hold.displaysAsleep = false
        tick(hold, at: 0, ended: true)
        tick(hold, at: 1, enabled: false)
        #expect(armed(hold))
    }

    @Test("Cancelled intent stays cancelled; a request, input or reset clears the sources")
    func lifecycle() {
        let pending = fake()
        tick(pending, at: 0, holding: true, ended: true, decisionHolds: true)
        pending.controller.cancelHoldEndSleep("hold cancelled")
        tick(pending, at: 1, finished: true)
        tick(pending, at: 2)
        #expect(!armed(pending) && pending.sleeps == 0)

        let input = fake()
        tick(input, at: 0, ended: true)
        input.idle = 10
        tick(input, at: 60)
        #expect(input.controller.afterWork.state == .idle && input.controller.afterWork.sources.isEmpty)

        let reset = fake()
        tick(reset, at: 0, holding: true, ended: true, decisionHolds: true)
        reset.controller.reset()
        #expect(!reset.controller.holdEnd.isPending)
    }

    @Test("A hold-end arm waits on PS1's guards: waiting agent, screen on, lid closed, audio, stale read")
    func waits() {
        let cases: [(String, (FakeReleaseSleep) -> Void, String?)] = [
            ("waiting", { _ in }, "agent waiting"),
            ("screen on", { $0.displaysAsleep = false }, nil),
            ("lid closed", { $0.lidClosed = true }, nil),
            ("audio", { $0.audio = true }, nil),
        ]
        for (name, block, blocker) in cases {
            let f = fake()
            tick(f, at: 0, ended: true)
            block(f)
            for offset in 1...3 { tick(f, at: TimeInterval(offset), blocker: blocker) }
            #expect(f.sleeps == 0 && armed(f), "\(name)")
        }
        let stale = fake()
        tick(stale, at: 0, ended: true)
        for offset in 1...3 { tick(stale, at: TimeInterval(offset), fresh: false) }
        #expect(stale.sleeps == 0 && armed(stale))
    }

    @Test("A pending vigil sleep request wins over a hold-end request")
    func agentRequestWins() {
        let f = fake()
        f.controller.requestAgentSleep(.init(.now), now: now)
        tick(f, at: 0, ended: true)
        tick(f, at: 1)
        #expect(f.sleeps == 0)
    }
}

/// PS1a through a running ThreadStore with fake power, sensors and clocks.
@MainActor
@Suite("Hold-end sleep (PS1a): store")
struct HoldEndSleepStoreTests {
    let t0 = Date()

    func thread(_ state: ThreadState) -> ThreadSummary {
        ThreadSummary(
            threadId: "t1", title: "Fix tests", projectId: nil, projectTitle: nil, updatedAt: nil, snoozedUntil: nil,
            isMuted: false, pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
            hasRunning: state == .working, runningSince: nil, hasUnknownTurnState: false, state: state,
            observedStateSince: t0, runtimeStatus: state == .working ? "running" : nil)
    }

    /// A running store, lid open, protection off, a 60 s stop grace, healthy idle threads at `t0`.
    func makeStore(_ f: FakeReleaseSleep, setting: Bool = true) -> ThreadStore {
        f.lidClosed = false
        let assertion = PowerAssertionController(operations: .init(create: { _ in (0, 7) }, rename: { _, _ in 0 }, release: { _ in 0 }))
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-hold-end"), powerAssertion: assertion,
                                batteryMonitor: BatteryMonitor(reader: { nil }),
                                closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }),
                                releaseSleep: f.controller, lidClosed: { false })
        store.afterAgentsStop = 60
        store.holdEndSleepEnabled = setting
        store.start()
        seed(store, .idle, at: 0)
        return store
    }

    func seed(_ store: ThreadStore, _ state: ThreadState, at offset: TimeInterval) {
        store.seedForPreview(threads: [thread(state)], health: .ok(at: t0.addingTimeInterval(offset)), now: t0.addingTimeInterval(offset))
    }

    func at(_ store: ThreadStore, _ offset: TimeInterval) {
        store.evaluateKeepAwake(now: t0.addingTimeInterval(offset), freshRead: true)
    }

    func service(_ store: ThreadStore) -> CLIService {
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: { Date() }, probe: { _ in throw CodexUsageError.timedOut })
        return CLIService(threads: store, codex: codex, claude: [], accountFolders: { [:] },
                          t3SettingsURL: URL(fileURLWithPath: "/nonexistent/settings.json"))
    }

    func armedByHoldEnd(_ f: FakeReleaseSleep) -> Bool {
        if case .armed = f.controller.afterWork.state { f.controller.afterWork.sources.contains(.holdEnd) } else { false }
    }

    /// Agents work through the expiry at 120 s, so the hold-end sleep is pending.
    func pendingStore(_ f: FakeReleaseSleep) -> ThreadStore {
        let store = makeStore(f)
        seed(store, .working, at: 1)
        store.hold = .until(t0.addingTimeInterval(120))
        at(store, 60)
        at(store, 120)
        #expect(store.holdEndSleepPending && store.keepAwakeDecision.hold)
        return store
    }

    /// Agents stop at 130 s; the 60 s grace ends at 190 s with a finished release.
    func finish(_ store: ThreadStore) {
        seed(store, .idle, at: 130)
        at(store, 190)
        at(store, 191)
    }

    @Test("An expiry Automatic releases arms by hold end; the next fresh read requests once")
    func releasedExpiry() {
        let f = FakeReleaseSleep()
        let store = makeStore(f)
        defer { store.stop() }
        store.hold = .until(t0.addingTimeInterval(120))
        #expect(store.sleepAtHoldEnd == true)
        at(store, 60)
        at(store, 120)
        #expect(store.hold == .automatic && armedByHoldEnd(f))
        at(store, 121)
        #expect(f.sleeps == 1)
    }

    @Test("Agents working at expiry: pending, the notification flag is set, the finished release arms once")
    func pendingThenFinished() {
        let f = FakeReleaseSleep()
        let store = pendingStore(f)
        defer { store.stop() }
        finish(store)
        #expect(f.sleeps == 1 && !store.holdEndSleepPending)
        for offset in 192...195 { at(store, TimeInterval(offset)) }
        #expect(f.sleeps == 1)
    }

    @Test("Touching the Mac at expiry: nothing pends, so stepping away later doesn't sleep it")
    func activeAtExpiry() {
        let f = FakeReleaseSleep()
        let store = makeStore(f)
        defer { store.stop() }
        seed(store, .working, at: 1)
        store.hold = .until(t0.addingTimeInterval(120))
        f.idle = 5
        at(store, 120)
        #expect(!store.holdEndSleepPending)
        f.idle = 900
        finish(store)
        #expect(f.sleeps == 0)
    }

    @Test("An expiry crossed during sleep never arms: 1 s and 59 s before the wake")
    func crossedDuringSleep() {
        for late in [1.0, 59.0] {
            let f = FakeReleaseSleep()
            let store = makeStore(f)
            defer { store.stop() }
            store.hold = .until(t0.addingTimeInterval(120))
            at(store, 100)
            f.asleep += 300
            store.handleWake(now: t0.addingTimeInterval(120 + late))
            at(store, 121 + late)
            at(store, 122 + late)
            #expect(store.hold == .automatic && !armedByHoldEnd(f) && f.sleeps == 0, "\(late) s")
        }
    }

    @Test("A sleep seen by a fresh read before the wake handler drops an armed or pending hold-end sleep")
    func sleepSeenBeforeWake() {
        let f = FakeReleaseSleep()
        let store = makeStore(f)
        defer { store.stop() }
        f.displaysAsleep = false
        store.hold = .until(t0.addingTimeInterval(120))
        at(store, 100)
        at(store, 120)
        #expect(armedByHoldEnd(f))
        f.asleep += 300
        f.displaysAsleep = true
        at(store, 425)  // no handleWake yet
        at(store, 426)
        #expect(!armedByHoldEnd(f) && f.sleeps == 0)

        let g = FakeReleaseSleep()
        let pending = pendingStore(g)
        defer { pending.stop() }
        g.asleep += 300
        at(pending, 125)
        #expect(!pending.holdEndSleepPending)
        finish(pending)
        #expect(g.sleeps == 0)
    }

    @Test("A deadline crossed while the store was stopped never arms on restart")
    func expiredWhileStopped() {
        let f = FakeReleaseSleep()
        let store = makeStore(f)
        defer { store.stop() }
        store.stop()
        store.setHold(.until(t0.addingTimeInterval(-5)), sleepAtEnd: true)
        store.start()
        at(store, 1)
        at(store, 2)
        #expect(store.hold == .automatic && !armedByHoldEnd(f) && f.sleeps == 0)
    }

    @Test("A live expiry first seen 59 s late arms; 60 s late doesn't")
    func freshnessBoundary() {
        for (late, arms) in [(59.0, true), (60.0, false)] {
            let f = FakeReleaseSleep()
            let store = makeStore(f)
            defer { store.stop() }
            store.hold = .until(t0.addingTimeInterval(120))
            at(store, 100)
            at(store, 120 + late)
            #expect(armedByHoldEnd(f) == arms, "\(late) s")
        }
    }

    @Test("vigil hold cancel drops a pending sleep after expiry and an armed one")
    func cliCancel() throws {
        let f = FakeReleaseSleep()
        let store = pendingStore(f)
        defer { store.stop() }
        let cli = service(store)
        let pendingReport = try #require(cli.handle(CLIRequest(.hold, hold: .status)).hold)
        #expect(pendingReport.sleepPending == true && pendingReport.kind == "automatic")
        #expect(cli.handle(CLIRequest(.hold, hold: .cancel)).hold?.cancelled == false)
        #expect(!store.holdEndSleepPending)
        finish(store)
        #expect(f.sleeps == 0)

        let g = FakeReleaseSleep()
        let armedStore = makeStore(g)
        defer { armedStore.stop() }
        g.displaysAsleep = false
        armedStore.hold = .until(t0.addingTimeInterval(120))
        at(armedStore, 120)
        #expect(armedByHoldEnd(g))
        _ = service(armedStore).handle(CLIRequest(.hold, hold: .cancel))
        #expect(g.controller.afterWork.state == .idle)
        g.displaysAsleep = true
        at(armedStore, 121)
        at(armedStore, 122)
        #expect(g.sleeps == 0)
    }

    @Test("A hold choice, a wake or turning the setting off drops it; turning it back on resurrects nothing")
    func drops() {
        for kind in ["hold", "wake", "setting"] {
            let f = FakeReleaseSleep()
            let store = pendingStore(f)
            defer { store.stop() }
            switch kind {
            case "hold": store.hold = .untilDismissed; store.hold = .automatic
            case "wake": store.handleWake(now: t0.addingTimeInterval(125))
            default: store.holdEndSleepEnabled = false; store.holdEndSleepEnabled = true
            }
            #expect(!store.holdEndSleepPending, "\(kind)")
            finish(store)
            #expect(f.sleeps == 0, "\(kind)")
        }
    }

    @Test("Stop and start on the same store forget the pending sleep and the override")
    func stopStart() {
        let f = FakeReleaseSleep()
        let store = pendingStore(f)
        defer { store.stop() }
        store.stop()
        #expect(!store.holdEndSleepPending)
        store.start()
        seed(store, .working, at: 125)
        finish(store)
        #expect(f.sleeps == 0)

        let g = FakeReleaseSleep()
        let other = makeStore(g, setting: false)
        defer { other.stop() }
        other.setHold(.until(t0.addingTimeInterval(120)), sleepAtEnd: true)
        other.stop()
        other.start()
        #expect(other.holdEndSleepOverride == nil && other.sleepAtHoldEnd == false)
    }

    @Test("--sleep with the setting already off arms, ungated by agent sleep; --no-sleep with it on doesn't")
    func overrides() {
        let f = FakeReleaseSleep()
        let off = makeStore(f, setting: false)
        defer { off.stop() }
        #expect(!off.agentSleepEnabled)
        off.setHold(.until(t0.addingTimeInterval(120)), sleepAtEnd: true)
        #expect(off.sleepAtHoldEnd == true)
        at(off, 120)
        #expect(armedByHoldEnd(f) && off.holdEndSleepOverride == nil)

        let g = FakeReleaseSleep()
        let on = makeStore(g)
        defer { on.stop() }
        on.setHold(.until(t0.addingTimeInterval(120)), sleepAtEnd: false)
        at(on, 120)
        #expect(!armedByHoldEnd(g))
    }

    @Test("A deadline already passed when setHold runs still uses its --sleep/--no-sleep override")
    func overrideInstalledBeforeExpiry() {
        for (setting, sleepAtEnd) in [(true, false), (false, true)] {
            let f = FakeReleaseSleep()
            let store = makeStore(f, setting: setting)
            defer { store.stop() }
            store.setHold(.until(Date().addingTimeInterval(-1)), sleepAtEnd: sleepAtEnd)
            #expect(store.hold == .automatic)
            #expect(armedByHoldEnd(f) == sleepAtEnd, "setting \(setting), override \(sleepAtEnd)")
            #expect(store.holdEndSleepOverride == nil)
        }
    }

    @Test("Turning the setting from on to off cancels a running --sleep hold's override; off→on→off does too")
    func onToOffCancelsOverride() {
        for startOn in [true, false] {
            let f = FakeReleaseSleep()
            let store = makeStore(f, setting: startOn)
            defer { store.stop() }
            store.setHold(.until(t0.addingTimeInterval(120)), sleepAtEnd: true)
            if !startOn { store.holdEndSleepEnabled = true }
            store.holdEndSleepEnabled = false
            #expect(store.sleepAtHoldEnd == false)
            at(store, 120)
            #expect(!armedByHoldEnd(f))
        }
    }

    @Test("+15 keeps the override; any other hold choice drops it; holds that aren't timed never arm")
    func extendAndReplace() {
        let f = FakeReleaseSleep()
        let store = makeStore(f, setting: false)
        defer { store.stop() }
        store.setHold(.until(t0.addingTimeInterval(120)), sleepAtEnd: true)
        store.extendHold(by: 900, now: t0.addingTimeInterval(60))
        #expect(store.hold == .until(t0.addingTimeInterval(1_020)) && store.sleepAtHoldEnd == true)
        store.hold = .until(t0.addingTimeInterval(1_800))
        #expect(store.sleepAtHoldEnd == false)

        let g = FakeReleaseSleep()
        let manual = makeStore(g)
        defer { manual.stop() }
        for hold in [KeepAwakeHold.untilDismissed, .untilLidOpens] {
            manual.hold = hold
            #expect(manual.sleepAtHoldEnd == nil)
            at(manual, 60)
            manual.hold = .automatic
            at(manual, 61)
            #expect(!armedByHoldEnd(g))
        }
    }
}
