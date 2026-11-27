import Foundation
import Testing
@testable import Vigil

/// Fake sensors and sleep call; the live IOKit request is only exercised by the native check.
@MainActor
final class FakeReleaseSleep {
    var lidClosed: Bool? = true
    var external = false
    var idle: TimeInterval = 600
    var result: Int32 = 0
    var sleeps = 0
    var sensorReads = 0
    /// PS1 sensors; CL6 tests never read them.
    var displaysAsleep: Bool? = true
    var audio: Bool? = false
    var displayReads = 0
    var audioReads = 0
    var onAudioRead: (() -> Void)?
    /// PS1's monotonic clock; tests advance it with their offsets.
    var uptime: TimeInterval = 0
    /// PS1a's seconds-asleep clock; tests raise it to simulate a sleep between ticks.
    var asleep: TimeInterval = 0

    lazy var controller = ReleaseSleepController(operations: .init(
        lidClosed: { [unowned self] in sensorReads += 1; return lidClosed },
        externalDisplayActive: { [unowned self] in external },
        idleSeconds: { [unowned self] in idle },
        sleepNow: { [unowned self] in sleeps += 1; return result },
        displaysAsleep: { [unowned self] in displayReads += 1; return displaysAsleep },
        audioActive: { [unowned self] in audioReads += 1; onAudioRead?(); return audio },
        uptime: { [unowned self] in uptime },
        asleepSeconds: { [unowned self] in asleep }
    ))

    /// Inert operations for stores that never expect a sleep request.
    nonisolated static let inert = ReleaseSleepController.Operations(
        lidClosed: { false }, externalDisplayActive: { true }, idleSeconds: { 0 },
        sleepNow: { Issue.record("Unexpected sleep request"); return 0 }
    )
}

@MainActor
@Suite("Release sleep (CL6)")
struct ReleaseSleepTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// One evaluation; `count` is the closed-lid controller's release counter.
    func tick(_ f: FakeReleaseSleep, count: Int, enabled: Bool = true, protection: Bool = true,
              holding: Bool = false, readbackOff: Bool = true, agents: Bool = false) {
        f.controller.evaluate(releaseCount: count, enabled: enabled, protectionOn: protection, holding: holding,
                              readbackOff: readbackOff, agentRowsActive: agents, now: now)
    }

    @Test("A protected release arms, then requests sleep once")
    func armsAndFiresOnce() {
        let f = FakeReleaseSleep()
        tick(f, count: 0)
        #expect(f.controller.rule.state == .idle && f.sensorReads == 0)
        tick(f, count: 1)
        #expect(f.controller.rule.state == .armed(since: now))
        tick(f, count: 1)
        #expect(f.sleeps == 1 && f.controller.rule.state == .done)
        for _ in 0..<5 { tick(f, count: 1) }
        #expect(f.sleeps == 1)
        #expect(f.controller.lastFailure == nil)
    }

    @Test("Setting off or protection off never arms")
    func neverArmsWhenOff() {
        let f = FakeReleaseSleep()
        tick(f, count: 1, enabled: false)
        tick(f, count: 1)
        tick(f, count: 2, protection: false)
        tick(f, count: 2)
        #expect(f.controller.rule.state == .idle && f.sleeps == 0 && f.sensorReads == 0)
    }

    @Test("Lid opened, a new hold, the setting or protection turned off while armed each cancel")
    func cancels() {
        let f = FakeReleaseSleep()
        f.idle = 0
        tick(f, count: 1)
        f.lidClosed = false
        tick(f, count: 1)
        #expect(f.controller.rule.state == .idle)
        f.lidClosed = true
        f.idle = 600
        tick(f, count: 1)
        #expect(f.sleeps == 0)

        for cancel in 0..<3 {
            let g = FakeReleaseSleep()
            g.idle = 0
            tick(g, count: 1)
            switch cancel {
            case 0: tick(g, count: 1, holding: true)
            case 1: tick(g, count: 1, enabled: false)
            default: tick(g, count: 1, protection: false)
            }
            #expect(g.controller.rule.state == .idle)
            g.idle = 600
            tick(g, count: 1)
            #expect(g.sleeps == 0)
        }
    }

    @Test("An external display, user activity, agent rows, readback on or an unreadable lid wait while armed")
    func waits() {
        let f = FakeReleaseSleep()
        tick(f, count: 1)
        f.external = true
        tick(f, count: 1)
        f.external = false
        f.idle = 119
        tick(f, count: 1)
        f.idle = 120
        tick(f, count: 1, agents: true)
        tick(f, count: 1, readbackOff: false)
        f.lidClosed = nil
        for _ in 0..<3 { tick(f, count: 1) }
        #expect(f.sleeps == 0 && f.controller.rule.state == .armed(since: now))
        f.lidClosed = true
        tick(f, count: 1)
        #expect(f.sleeps == 1)
    }

    @Test("Each release gets at most one request; the next hold re-enables it")
    func oneRequestPerRelease() {
        let f = FakeReleaseSleep()
        tick(f, count: 1)
        tick(f, count: 1)
        tick(f, count: 1, holding: true)
        #expect(f.controller.rule.state == .idle)
        tick(f, count: 2)
        tick(f, count: 2)
        #expect(f.sleeps == 2)
    }

    @Test("A refused request sets lastFailure, is not retried, and clears on the next hold")
    func failure() {
        let f = FakeReleaseSleep()
        f.result = -536_870_207
        tick(f, count: 1)
        tick(f, count: 1)
        tick(f, count: 1)
        #expect(f.sleeps == 1 && f.controller.lastFailure == -536_870_207)
        tick(f, count: 1, holding: true)
        #expect(f.controller.lastFailure == nil)
    }

    @Test("Reset forgets an armed request")
    func reset() {
        let f = FakeReleaseSleep()
        tick(f, count: 1)
        f.controller.reset()
        tick(f, count: 1)
        #expect(f.controller.rule.state == .idle && f.sleeps == 0)
    }

    @Test("Through ThreadStore: only a hold-to-release with protection on and readback 0 requests sleep")
    func threadStoreWiring() {
        var sleepDisabled = "0"
        let closedLid = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" { sleepDisabled = arguments.last!; return (0, Data()) }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        })
        let f = FakeReleaseSleep()
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 7) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: closedLid, releaseSleep: f.controller)
        closedLid.enabled = true
        store.start()
        defer { store.stop() }
        #expect(closedLid.releaseCount == 0)
        store.hold = .untilDismissed
        #expect(closedLid.state == .active)
        // The fixture never reads T3, so Automatic holds for "tracking lost" until its retry ends.
        store.hold = .automatic
        #expect(closedLid.releaseCount == 0 && closedLid.state == .active)
        let later = Date().addingTimeInterval(3_600)
        store.evaluateKeepAwake(now: later)
        #expect(closedLid.releaseCount == 1 && closedLid.state == .inactive)
        store.evaluateKeepAwake(now: later)
        #expect(f.sleeps == 1)
        store.releaseSleepEnabled = false
        store.hold = .untilDismissed
        store.hold = .automatic
        store.evaluateKeepAwake(now: later)
        store.evaluateKeepAwake(now: later)
        #expect(closedLid.releaseCount == 2 && f.sleeps == 1)
    }

    @Test("Outside the packaged app the default operations never read the lid or sleep")
    func defaultOperationsAreInertUnderTests() {
        let ops = ReleaseSleepController.Operations.default
        #expect(ops.lidClosed() == nil && ops.externalDisplayActive() && ops.sleepNow() != 0)
    }
}
