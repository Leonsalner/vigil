import Foundation
import Testing
@testable import Vigil
import VigilCLICore

private let base = Date(timeIntervalSince1970: 1_800_000_000)
private let healthy = ReadHealth.ok(at: base)

private func thread(_ id: String, _ state: ThreadState = .working, path: String? = nil, runtime: String? = "running",
                    background: Int = 0, subagents: Int = 0, title: String = "Fix tests") -> ThreadSummary {
    ThreadSummary(
        threadId: id, title: title, projectId: nil, projectTitle: nil, updatedAt: nil, snoozedUntil: nil, isMuted: false,
        pendingApprovalCount: 0, pendingUserInputCount: state == .waiting ? 1 : 0, hasActionableProposedPlan: false,
        hasRunning: state == .working && runtime != nil, runningSince: nil, hasUnknownTurnState: false, state: state,
        observedStateSince: base, runtimeStatus: state == .working ? runtime : nil, runningSubagentCount: subagents,
        backgroundWorkCount: background, workPath: path)
}

/// `vigil sleep` (1.1 phase 2) against fake sleep, clocks and HID idle time. Nothing ever sleeps.
@MainActor
@Suite("Agent sleep (1.1 phase 2)")
struct AgentSleepTests {
    /// One agent evaluation `t` seconds after `base` on the fake monotonic clock.
    @discardableResult
    func tick(_ f: FakeReleaseSleep, at t: TimeInterval, threads: [ThreadSummary] = [], health: ReadHealth = healthy,
              enabled: Bool = true, freshRead: Bool = true) -> Bool {
        f.uptime = t
        return f.controller.evaluateAgentSleep(enabled: enabled, threads: threads, health: health, freshRead: freshRead,
                                               now: base.addingTimeInterval(t))
    }

    /// A running store with fake power operations, holding Until I dismiss.
    func holdingStore(_ f: FakeReleaseSleep) -> (store: ThreadStore, assertion: PowerAssertionController) {
        let closedLid = ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
        let assertion = PowerAssertionController(operations: .init(create: { _ in (0, 7) }, rename: { _, _ in 0 }, release: { _ in 0 }))
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-agent-sleep"), powerAssertion: assertion,
                                batteryMonitor: BatteryMonitor(reader: { nil }), closedLid: closedLid,
                                releaseSleep: f.controller, lidClosed: { false })
        store.agentSleepEnabled = true
        store.start()
        store.hold = .untilDismissed
        return (store, assertion)
    }

    func isCounting(_ f: FakeReleaseSleep) -> Bool {
        if case .counting = f.controller.agent.phase { true } else { false }
    }

    @Test("now: the store holds through a 15 s countdown, then lets go, turns protection off and sleeps once")
    func nowThroughStore() {
        let f = FakeReleaseSleep()
        var sleepDisabled = "0"
        let closedLid = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" { sleepDisabled = arguments.last!; return (0, Data()) }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        })
        closedLid.enabled = true
        let assertion = PowerAssertionController(operations: .init(create: { _ in (0, 7) }, rename: { _, _ in 0 }, release: { _ in 0 }))
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-agent-sleep"), powerAssertion: assertion,
                                batteryMonitor: BatteryMonitor(reader: { nil }), closedLid: closedLid,
                                releaseSleep: f.controller, lidClosed: { false })
        store.agentSleepEnabled = true
        store.start()
        defer { store.stop() }
        store.hold = .untilDismissed
        let start = Date()
        func at(_ t: Int) { f.uptime = TimeInterval(t); store.evaluateKeepAwake(now: start.addingTimeInterval(TimeInterval(t))) }
        f.uptime = 0
        store.releaseSleep.requestAgentSleep(.init(.now, title: "Fix tests"), now: start)
        for t in 1...14 { at(t) }
        #expect(f.sleeps == 0 && assertion.assertionID != nil && sleepDisabled == "1")
        at(15)
        #expect(f.sleeps == 1)
        #expect(assertion.assertionID == nil && sleepDisabled == "0" && closedLid.state == .inactive)
        #expect(!store.keepAwakeDecision.hold, "the panel and CLI must report the released hold during the hold-off")
        #expect(store.keepAwakeDisplayLine == "Not holding — sleep requested by an agent")
        #expect(AwakeLine.text(decision: store.keepAwakeDecision, failed: false, now: start,
                              hold: .until(start.addingTimeInterval(60))) == "Sleep allowed · requested by agent")
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: { base },
                                    probe: { _ in throw CodexUsageError.timedOut })
        let cli = CLIService(threads: store, codex: codex, claude: [], accountFolders: { [:] })
        #expect(cli.status()?.awake == false && cli.status()?.reason == "Sleep allowed · requested by agent")
        #expect(store.releaseSleep.agent.request == nil)
        // The lid reads closed (fake), so CL6 arms on this release but is skipped: one request per release.
        for t in 16...40 { at(t) }
        #expect(f.sleeps == 1 && assertion.assertionID == nil && sleepDisabled == "0")
        store.handleWake()
        #expect(assertion.assertionID != nil && sleepDisabled == "1")
        #expect(store.keepAwakeDecision.hold)
    }

    @Test("After the sleep request, the user's own hold choice ends the 60 s hold-off; a refusal keeps its caption")
    func holdOffEnds() {
        let start = Date()
        let refused = FakeReleaseSleep()
        refused.result = 1
        let a = holdingStore(refused)
        defer { a.store.stop() }
        refused.uptime = 0
        a.store.releaseSleep.requestAgentSleep(.init(.now), now: start)
        for t in 1...16 { refused.uptime = TimeInterval(t); a.store.evaluateKeepAwake(now: start.addingTimeInterval(TimeInterval(t))) }
        #expect(refused.sleeps == 1 && a.store.releaseSleep.lastFailure != nil && a.assertion.assertionID == nil)
        a.store.hold = .automatic
        a.store.hold = .untilDismissed
        #expect(a.assertion.assertionID != nil, "after a refusal, a hold chosen by the user applies at once")

        let slept = FakeReleaseSleep()
        let b = holdingStore(slept)
        defer { b.store.stop() }
        slept.uptime = 0
        b.store.releaseSleep.requestAgentSleep(.init(.now), now: start)
        for t in 1...15 { slept.uptime = TimeInterval(t); b.store.evaluateKeepAwake(now: start.addingTimeInterval(TimeInterval(t))) }
        #expect(slept.sleeps == 1 && b.assertion.assertionID == nil)
        b.store.hold = .automatic
        b.store.hold = .untilDismissed
        #expect(b.assertion.assertionID != nil, "a hold chosen by the user applies at once")
    }

    @Test("Protection on with the sudo rule missing: setup needed stays, yet sleep reads off, so the request goes ahead")
    func setupNeededStillSleeps() {
        let f = FakeReleaseSleep()
        let closedLid = ClosedLidController(run: { executable, _ in
            executable == "/usr/bin/sudo" ? (1, Data()) : (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8))
        })
        closedLid.enabled = true
        let assertion = PowerAssertionController(operations: .init(create: { _ in (0, 7) }, rename: { _, _ in 0 }, release: { _ in 0 }))
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-agent-sleep"), powerAssertion: assertion,
                                batteryMonitor: BatteryMonitor(reader: { nil }), closedLid: closedLid,
                                releaseSleep: f.controller, lidClosed: { false })
        store.agentSleepEnabled = true
        store.start()
        defer { store.stop() }
        let start = Date()
        f.uptime = 0
        store.releaseSleep.requestAgentSleep(.init(.now), now: start)
        for t in 1...15 {
            f.uptime = TimeInterval(t)
            if t == 5 { closedLid.tick() }
            store.evaluateKeepAwake(now: start.addingTimeInterval(TimeInterval(t)))
        }
        #expect(closedLid.state == .setupNeeded)
        #expect(f.sleeps == 1 && f.controller.lastFailure == nil)
    }

    @Test("A when-done countdown fires only on a fresh T3 read")
    func whenDoneNeedsFreshRead() {
        let f = FakeReleaseSleep()
        f.controller.requestAgentSleep(.init(.whenDone(threadID: "t")), now: base)
        let finished = [thread("t", .idle)]
        #expect(!tick(f, at: 1, threads: finished))
        #expect(isCounting(f))
        for t in 2...20 { #expect(!tick(f, at: TimeInterval(t), threads: finished, freshRead: false)) }
        #expect(tick(f, at: 21, threads: finished, freshRead: true))
    }

    @Test("Closed-lid protection that doesn't read back off: no sleep, the shared failure caption")
    func protectionStillOn() {
        let f = FakeReleaseSleep()
        f.controller.performAgentSleep(protectionOff: false)
        #expect(f.sleeps == 0 && f.controller.lastFailure != nil)
    }

    @Test("Any input during the countdown cancels it, except the first 2 s (the Return key that ran the command)")
    func inputCancels() {
        let f = FakeReleaseSleep()
        f.controller.requestAgentSleep(.init(.now), now: base)
        f.idle = 0.2  // the Return key released 0.2 s ago, seen 1 s and 2 s in
        #expect(!tick(f, at: 1))
        f.idle = 1.2
        #expect(!tick(f, at: 2))
        #expect(f.controller.agent.request != nil, "the key that ran the command doesn't cancel")
        f.idle = 600
        #expect(!tick(f, at: 3))
        f.idle = 1  // a key press 1 s ago, 4 s in
        #expect(!tick(f, at: 4))
        #expect(f.controller.agent.request == nil)
        f.idle = 600
        for t in 5...20 { #expect(!tick(f, at: TimeInterval(t))) }
    }

    @Test("Cancel from the panel or the setting; the row's copy")
    func cancelAndRowText() {
        let f = FakeReleaseSleep()
        f.controller.requestAgentSleep(.init(.now, title: "Fix tests"), now: base)
        #expect(AgentSleepRow.text(f.controller.agent.phase, now: base.addingTimeInterval(3)) == "Sleep requested by agent · Fix tests · 0:12")
        f.controller.cancelAgentSleep("panel")
        #expect(f.controller.agent.request == nil && AgentSleepRow.text(f.controller.agent.phase, now: base) == nil)
        f.controller.requestAgentSleep(.init(.now), now: base)
        #expect(AgentSleepRow.text(f.controller.agent.phase, now: base) == "Sleep requested by agent · 0:15")
        #expect(!tick(f, at: 1, enabled: false))
        #expect(f.controller.agent.request == nil)
        f.controller.requestAgentSleep(.init(.whenDone(threadID: "t"), title: "Fix tests"), now: base)
        #expect(AgentSleepRow.text(f.controller.agent.phase, now: base) == "Sleep when Fix tests finishes")

        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-agent-sleep"),
                                closedLid: ClosedLidController(run: { _, _ in (1, Data()) }), releaseSleep: f.controller)
        store.agentSleepEnabled = true
        #expect(f.controller.agent.request != nil)
        store.agentSleepEnabled = false
        #expect(f.controller.agent.request == nil)
    }

    @Test("Thread matching: one working thread holding the folder; none; several; the deepest path wins")
    func matching() {
        let threads = [
            thread("a", path: "/repo"), thread("b", path: "/wt/b"), thread("idle", .idle, path: "/wt/idle"),
            thread("nested", path: "/wt/b/sub"),
        ]
        #expect(AgentSleepRule.match(cwd: "/wt/b", threads: threads) == .one(threads[1]))
        #expect(AgentSleepRule.match(cwd: "/wt/b/Sources/x/", threads: threads) == .one(threads[1]))
        #expect(AgentSleepRule.match(cwd: "/wt/b/sub/deeper", threads: threads) == .one(threads[3]))
        #expect(AgentSleepRule.match(cwd: "/wt/idle", threads: threads) == .none, "only working threads match")
        #expect(AgentSleepRule.match(cwd: "/wt/bb", threads: threads) == .none)
        #expect(AgentSleepRule.match(cwd: "/elsewhere", threads: threads + [thread("nil")]) == .none, "no path never matches")
        let shared = [thread("p1", path: "/repo"), thread("p2", path: "/repo"), thread("p3", .idle, path: "/repo")]
        #expect(AgentSleepRule.match(cwd: "/repo/Sources", threads: shared) == .several(["p1", "p2"]))
    }

    @Test("Thread matching resolves symlinks: a worktree recorded through a link matches the physical cwd")
    func matchingSymlink() throws {
        let dir = URL(fileURLWithPath: "/tmp/vigil-swarm-cli").appendingPathComponent("vigil-match-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real/wt")
        try FileManager.default.createDirectory(at: real.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let threads = [thread("t", path: link.path)]
        #expect(AgentSleepRule.match(cwd: real.appendingPathComponent("Sources").path, threads: threads) == .one(threads[0]))
    }

    @Test("when-done waits while the thread works, has background work or agents, or others work, are unknown or the read is unhealthy")
    func whenDoneWaits() {
        let f = FakeReleaseSleep()
        f.controller.requestAgentSleep(.init(.whenDone(threadID: "t"), title: "Fix tests"), now: base)
        let done = thread("t", .idle)
        let blocked: [(String, [ThreadSummary], ReadHealth)] = [
            ("turn running", [thread("t")], healthy),
            ("background work (B13)", [thread("t", runtime: nil, background: 1)], healthy),
            ("running agents", [thread("t", .idle, subagents: 1)], healthy),
            ("another agent working", [done, thread("o")], healthy),
            ("another waiting thread's background work", [done, thread("o", .waiting, background: 1)], healthy),
            ("another agent's subagents", [done, thread("o", .idle, subagents: 2)], healthy),
            ("unknown state", [done, thread("o", .unknown(reason: "x"))], healthy),
            ("unhealthy read", [done], .stale(lastGood: base, error: "locked")),
        ]
        for (index, (name, threads, health)) in blocked.enumerated() {
            #expect(!tick(f, at: TimeInterval(index + 1), threads: threads, health: health), "\(name)")
            #expect(!isCounting(f), "\(name)")
        }
        #expect(f.controller.agent.request?.threadID == "t")
    }

    @Test("A thread waiting on the user doesn't block; it fires once, 15 s after the thread finishes")
    func whenDoneFires() {
        let f = FakeReleaseSleep()
        f.controller.requestAgentSleep(.init(.whenDone(threadID: "t")), now: base)
        #expect(!tick(f, at: 1, threads: [thread("t")]))
        let finished = [thread("t", .idle), thread("o", .waiting)]
        #expect(!tick(f, at: 5, threads: finished))
        #expect(isCounting(f))
        // Work starting again during the countdown goes back to waiting; finishing restarts it.
        #expect(!tick(f, at: 6, threads: [thread("t", .idle), thread("o")]))
        #expect(!isCounting(f))
        var fired: [Int] = []
        for t in 7...40 where tick(f, at: TimeInterval(t), threads: finished) { fired.append(t) }
        #expect(fired == [22])
        f.controller.performAgentSleep(protectionOff: true)
        #expect(f.sleeps == 1)
    }

    @Test("CL6 and PS1 never request while an agent request is pending, nor after it in the same release; a hold clears it")
    func sharedLimit() {
        let f = FakeReleaseSleep()  // lid closed, user away
        func cl6(count: Int, holding: Bool = false, at t: TimeInterval) {
            f.controller.evaluate(releaseCount: count, enabled: true, protectionOn: true, holding: holding,
                                  readbackOff: true, agentRowsActive: false, now: base.addingTimeInterval(t))
        }
        f.controller.requestAgentSleep(.init(.whenDone(threadID: "t")), now: base)
        cl6(count: 1, at: 1)
        cl6(count: 1, at: 2)
        #expect(f.sleeps == 0, "CL6 yields to the agent request")

        let ps1 = FakeReleaseSleep()
        ps1.lidClosed = false
        ps1.controller.requestAgentSleep(.init(.whenDone(threadID: "t")), now: base)
        for (t, finished) in [(0.0, true), (1.0, false)] {
            ps1.uptime = t
            ps1.controller.evaluateAfterWork(enabled: true, finishedRelease: finished, holding: false, confirmedWork: false,
                                             freshRead: true, readbackOff: true, threadBlocker: nil, now: base.addingTimeInterval(t))
        }
        #expect(ps1.sleeps == 0, "PS1 yields to the agent request")

        #expect(tick(f, at: 3, threads: [thread("t", .idle)]) == false)
        #expect(tick(f, at: 18, threads: [thread("t", .idle)]))
        f.controller.performAgentSleep(protectionOff: true)
        #expect(f.sleeps == 1)
        cl6(count: 2, at: 19)
        cl6(count: 2, at: 20)
        #expect(f.sleeps == 1, "one request per release")
        cl6(count: 2, holding: true, at: 21)
        cl6(count: 3, at: 22)
        cl6(count: 3, at: 23)
        #expect(f.sleeps == 2, "a hold starts a new release")
    }

    @Test("Quitting drops the request; a newer request replaces an older one")
    func quitAndReplace() {
        let f = FakeReleaseSleep()
        f.controller.requestAgentSleep(.init(.whenDone(threadID: "t")), now: base)
        let first = f.controller.agent.generation
        f.controller.requestAgentSleep(.init(.now, title: "Newer"), now: base)
        #expect(f.controller.agent.generation == first + 1)
        #expect(f.controller.agent.request == .init(.now, title: "Newer") && isCounting(f))
        f.controller.reset()
        #expect(f.controller.agent.request == nil)
        for t in 1...20 { #expect(!tick(f, at: TimeInterval(t))) }
    }
}

/// The `sleep` commands end to end: runner → real socket → CLIService → controller.
@MainActor
@Suite("Agent sleep CLI")
struct AgentSleepCLITests {
    struct Fixture {
        let store: ThreadStore
        let service: CLIService
        let url: URL
        let dir: URL
    }

    func fixture() throws -> Fixture {
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-agent-sleep"),
                                closedLid: ClosedLidController(run: { _, _ in (1, Data()) }),
                                releaseSleep: ReleaseSleepController(operations: FakeReleaseSleep.inert))
        store.seedForPreview(threads: [
            thread("main", path: "/repo", title: "Main"), thread("wt", path: "/wt/one", title: "Fix tests"),
            thread("p1", path: "/shared"), thread("p2", path: "/shared"), thread("other", .idle, path: "/x", title: "Other"),
        ], health: healthy, now: base)
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: { base }, probe: { _ in throw CodexUsageError.timedOut })
        let service = CLIService(threads: store, codex: codex, claude: [], accountFolders: { [:] },
                                 t3SettingsURL: URL(fileURLWithPath: "/nonexistent/settings.json"), now: { base })
        let dir = URL(fileURLWithPath: "/tmp/vigil-swarm-cli/vgl-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("vigil.sock")
        service.start(socketURL: url)
        return Fixture(store: store, service: service, url: url, dir: dir)
    }

    func run(_ f: Fixture, _ arguments: [String], cwd: String = "/wt/one/Sources") async -> CLIResult {
        let url = f.url
        return await Task.detached {
            let client = CLISocketClient(socketURL: url)
            return CLIRunner(send: { try client.send($0) }, fallbackFolders: { [:] }, executablePath: "/x/vigil", cwd: cwd).run(arguments)
        }.value
    }

    @Test("Setting off: now and when-done exit 3 naming the setting; cancel still exits 0")
    func settingOff() async throws {
        let f = try fixture()
        defer { f.service.stop(); try? FileManager.default.removeItem(at: f.dir) }
        for arguments in [["sleep", "now"], ["sleep", "when-done"]] {
            let result = await run(f, arguments)
            #expect(result.code == CLIExit.refused)
            #expect(result.stderr == "vigil: refused: agent sleep is off; turn on Settings › Keep Awake › Sleep › Let agents put the Mac to sleep\n")
        }
        #expect(await run(f, ["sleep", "cancel"]).code == CLIExit.ok)
        #expect(f.store.releaseSleep.agent.request == nil)
        let help = await run(f, ["sleep", "--help"])
        #expect(help.code == CLIExit.ok && help.stdout.contains("sleep"))
    }

    @Test("when-done: --thread wins, one cwd match arms; none or several exit 1 with pass --thread")
    func whenDoneMatching() async throws {
        let f = try fixture()
        defer { f.service.stop(); try? FileManager.default.removeItem(at: f.dir) }
        f.store.agentSleepEnabled = true
        let armed = await run(f, ["sleep", "when-done"])
        #expect(armed.code == CLIExit.ok)
        #expect(armed.stdout == "The Mac sleeps 15 s after Fix tests finishes, once no other agent is working. vigil sleep cancel or the Vigil panel stops it.\n")
        #expect(f.store.releaseSleep.agent.request == .init(.whenDone(threadID: "wt"), title: "Fix tests"))
        let none = await run(f, ["sleep", "when-done"], cwd: "/nowhere")
        #expect(none.code == CLIExit.usage && none.stderr == "vigil: No working T3 thread is in this folder; pass --thread <id>\n")
        let several = await run(f, ["sleep", "when-done"], cwd: "/shared/a")
        #expect(several.code == CLIExit.usage && several.stderr == "vigil: 2 working T3 threads are in this folder (p1, p2); pass --thread <id>\n")
        let explicit = await run(f, ["sleep", "when-done", "--thread", "other"], cwd: "/shared")
        #expect(explicit.code == CLIExit.ok)
        #expect(f.store.releaseSleep.agent.request == .init(.whenDone(threadID: "other"), title: "Other"))
        #expect(await run(f, ["sleep", "when-done", "--thread", "nope"]).code == CLIExit.usage)
        let status = await run(f, ["status"])
        #expect(status.stdout.hasSuffix("T3: healthy\nSleep: when Other finishes\n"))
    }

    @Test("now arms a countdown shown by status; cancel exits 0 whether or not one was pending")
    func nowStatusCancel() async throws {
        let f = try fixture()
        defer { f.service.stop(); try? FileManager.default.removeItem(at: f.dir) }
        f.store.agentSleepEnabled = true
        let now = await run(f, ["sleep", "now"])
        #expect(now.code == CLIExit.ok)
        #expect(now.stdout == "The Mac sleeps in 15 s. Any keyboard or mouse input, the Vigil panel or vigil sleep cancel stops it.\n")
        #expect((await run(f, ["status"])).stdout.hasSuffix("Sleep: in 15 s · requested by Fix tests\n"))
        #expect(f.service.pendingSleep() == PendingSleep(kind: "now", phase: "countdown", title: "Fix tests", secondsLeft: 15))
        let cancel = await run(f, ["sleep", "cancel"])
        #expect(cancel.code == CLIExit.ok && cancel.stdout == "Cancelled the sleep request.\n")
        #expect(f.store.releaseSleep.agent.request == nil)
        #expect((await run(f, ["sleep", "cancel"])).stdout == "No sleep request to cancel.\n")
        #expect(!(await run(f, ["status"])).stdout.contains("Sleep:"))
        #expect(await run(f, ["sleep"]).code == CLIExit.usage)
    }

    @Test("Vigil not running: cancel exits 0, now exits 2")
    func notRunning() {
        let runner = CLIRunner(send: { _ in throw CLIClientError.notRunning }, fallbackFolders: { [:] }, executablePath: "/x/vigil")
        #expect(runner.run(["sleep", "cancel"]).code == CLIExit.ok)
        #expect(runner.run(["sleep", "now"]).code == CLIExit.notRunning)
    }
}
