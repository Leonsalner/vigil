import AppKit
import Foundation
import Testing
import UserNotifications
@testable import Vigil
@testable import VigilCLICore

@MainActor
@Suite("CLI reset")
struct CLIResetTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    final class Notices {
        var posted: [VigilNotification] = []
        var removed: [String] = []
    }

    func rig(_ fake: InertResetUse, resets: BankedResets? = BankedResets(count: 2),
             clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
             probe: @escaping CodexUsageStore.Probe = { _ in
                 Issue.record("No CLI reset test may probe"); throw CodexUsageError.timedOut
             }) -> (CodexUsageStore, CLIService, Notices) {
        let store = CodexUsageStore(clock: clock, wallClock: { [now] in now },
            probe: probe,
            resetUse: { await fake.use($0) }, homeCheck: { _ in true })
        let snapshot = BankedResetUseTests().snapshot(resets)
        store.seedForPreview(.codex, snapshot: snapshot)
        store.seedForPreview(.codex2, snapshot: snapshot)
        let notices = Notices()
        store.cliResets.now = { [now] in now }
        store.cliResets.accountName = { _ in "Work account" }
        store.cliResets.post = { notices.posted.append($0) }
        store.cliResets.remove = { notices.removed.append($0) }
        let service = CLIService(threads: nil, codex: store, claude: [], accountFolders: { [:] },
            t3SettingsURL: URL(fileURLWithPath: "/nonexistent/settings.json"))
        return (store, service, notices)
    }

    func until(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await condition()), ContinuousClock.now < deadline { await Task.yield() }
        try #require(await condition())
    }

    actor HeldRefresh {
        private var continuation: CheckedContinuation<CodexUsageSnapshot, Never>?
        func read() async -> CodexUsageSnapshot {
            await withCheckedContinuation { continuation = $0 }
        }
        var waiting: Bool { continuation != nil }
        func release(_ snapshot: CodexUsageSnapshot) {
            continuation?.resume(returning: snapshot)
            continuation = nil
        }
    }

    @MainActor
    final class RefreshPoll {
        var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async { await withCheckedContinuation { waiters.append($0) } }
        func release() {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    final class RefreshClock: @unchecked Sendable {
        private let lock = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant { lock.withLock { instant } }
        func advance() { lock.withLock { instant = instant.advanced(by: .seconds(60)) } }
    }

    @Test("Force waits for refresh; duplicate requests share exactly one injected reset")
    func forceWaitsForRefresh() async throws {
        let fake = InertResetUse(hold: true)
        let probe = HeldRefresh(), poll = RefreshPoll()
        let (store, service, notices) = rig(fake, probe: { _ in await probe.read() })
        store.cliResets.allowForce = { true }
        store.waitForRefreshPoll = { await poll.wait() }
        #expect(store.refresh(account: .codex))
        try await until { await probe.waiting }
        let first = Task { await service.respond(CLIRequest(.reset, account: "codex", force: true)) }
        let second = Task { await service.respond(CLIRequest(.reset, account: "codex", force: true)) }
        try await until { poll.waiters.count == 2 }
        #expect(await fake.requests.isEmpty)
        #expect(notices.posted.isEmpty)
        let fresh = BankedResetUseTests().snapshot(BankedResets(count: 1, available: [BankedReset(id: "fresh-credit")]))
        await probe.release(fresh)
        try await until { !store.row(for: .codex).isRefreshing }
        poll.release()
        try await until { await fake.requests.count == 1 }
        #expect(await fake.requests.first?.creditID == "fresh-credit")
        await fake.release(CodexResetReport(outcome: .reset, reading: fresh))
        #expect(await first.value.reset?.success == true)
        #expect(await second.value.reset?.success == true)
        #expect(await fake.requests.count == 1)
    }

    @Test("Refresh finishes before the prompt; declining never consumes")
    func promptWaitsForRefresh() async throws {
        let fake = InertResetUse(), probe = HeldRefresh(), poll = RefreshPoll()
        let (store, service, notices) = rig(fake, probe: { _ in await probe.read() })
        store.waitForRefreshPoll = { await poll.wait() }
        #expect(store.refresh(account: .codex))
        try await until { await probe.waiting }
        let request = Task { await service.respond(CLIRequest(.reset, account: "codex")) }
        try await until { poll.waiters.count == 1 }
        #expect(store.cliResets.prompts.isEmpty && notices.posted.isEmpty)
        #expect(await fake.requests.isEmpty)
        await probe.release(BankedResetUseTests().snapshot(BankedResets(count: 1)))
        try await until { !store.row(for: .codex).isRefreshing }
        poll.release()
        try await until { store.cliResets.prompts[.codex] != nil }
        #expect(await fake.requests.isEmpty)
        store.cliResets.respond(.codex, accepted: false)
        #expect(await request.value.reset?.message == "Declined")
        #expect(await fake.requests.isEmpty)
    }

    @Test("Turning off force permission or the account during the wait refuses without consuming", arguments: [true, false])
    func switchOffDuringRefresh(forcePermission: Bool) async throws {
        let fake = InertResetUse(), probe = HeldRefresh(), poll = RefreshPoll()
        let (store, service, notices) = rig(fake, probe: { _ in await probe.read() })
        store.cliResets.allowForce = { true }
        store.waitForRefreshPoll = { await poll.wait() }
        #expect(store.refresh(account: .codex))
        try await until { await probe.waiting }
        let request = Task { await service.respond(CLIRequest(.reset, account: "codex", force: true)) }
        try await until { poll.waiters.count == 1 }
        if forcePermission { store.cliResets.allowForce = { false } }
        else { store.setEnabled(false, for: .codex) }
        await probe.release(BankedResetUseTests().snapshot(BankedResets(count: 1)))
        try await until { !store.row(for: .codex).isRefreshing }
        poll.release()
        #expect(await request.value.reset == ResetReport(message: forcePermission ? CLIResetController.forceOffText : "No reset available"))
        #expect(await fake.requests.isEmpty)
        #expect(notices.posted.isEmpty)
    }

    @Test("Refresh wait times out at the injected 60-second deadline without consuming")
    func refreshTimeout() async throws {
        let fake = InertResetUse(), probe = HeldRefresh(), clock = RefreshClock()
        let (store, service, notices) = rig(fake, clock: { clock.now() }, probe: { _ in await probe.read() })
        store.cliResets.allowForce = { true }
        store.waitForRefreshPoll = { clock.advance() }
        #expect(store.refresh(account: .codex))
        try await until { await probe.waiting }
        let response = await service.respond(CLIRequest(.reset, account: "codex", force: true))
        #expect(response.reset == ResetReport(message: "Still refreshing after 60 seconds; try again"))
        #expect(store.row(for: .codex).isRefreshing)
        #expect(await fake.requests.isEmpty)
        #expect(notices.posted.isEmpty)
        await probe.release(BankedResetUseTests().snapshot(BankedResets(count: 1)))
        store.stop()
    }

    @Test("Prompt Reset is the confirmation; duplicates join, with one B45 operation and the existing switch lock")
    func confirmedAndJoined() async throws {
        let fake = InertResetUse(hold: true)
        let (store, service, notices) = rig(fake)
        let first = Task { await service.respond(CLIRequest(.reset, account: "codex2")) }
        try await until { store.cliResets.prompts[.codex2] != nil }
        #expect(await fake.requests.isEmpty)
        #expect(notices.posted.count == 1)
        #expect(notices.posted[0].title == "An agent wants to use a banked reset on Work account")
        #expect(notices.posted[0].categoryID == VigilNotification.bankedResetCategory)
        let second = Task { await service.respond(CLIRequest(.reset, account: "codex2")) }
        // Queue a main-actor turn after the duplicate has registered.
        await Task.yield()
        store.cliResets.respond(.codex2, accepted: true)
        try await until { await fake.requests.count == 1 }
        #expect(store.accountSwitchLock(.codex2) == "A banked reset is running")
        #expect(store.cliResets.prompts.isEmpty)
        store.cliResets.respond(.codex2, accepted: true)
        store.cliResets.declinePrompts() // Dismissing the panel after confirmation cannot cancel a use.
        let report = CodexResetReport(outcome: .reset, reading: BankedResetUseTests().snapshot(BankedResets(count: 1)))
        await fake.release(report)
        #expect(await first.value.reset == ResetReport(message: report.statusText, success: true))
        #expect(await second.value.reset == ResetReport(message: report.statusText, success: true))
        #expect(await fake.requests.count == 1)
        #expect(notices.posted.count == 1 && notices.removed.contains(notices.posted[0].id))
        #expect(store.accountSwitchLock(.codex2) == nil)
    }

    @Test("Not now, service stop and the injected ten-minute expiry never consume")
    func declinesAndTimeout() async throws {
        for action in 0..<3 {
            let fake = InertResetUse()
            let (store, service, _) = rig(fake)
            if action == 2 { store.cliResets.waitForExpiry = {} }
            let task = Task { await service.respond(CLIRequest(.reset, account: "codex")) }
            if action != 2 {
                try await until { store.cliResets.prompts[.codex] != nil }
                if action == 0 { store.cliResets.respond(.codex, accepted: false) }
                else { store.cliResets.declinePrompts() }
            }
            #expect(await task.value.reset?.message == (action == 2 ? "No answer in 10 min" : "Declined"))
            #expect(await fake.requests.isEmpty)
            #expect(store.cliResets.prompts.isEmpty)
        }
        #expect(CLIResetController.promptLifetime == 600)
    }

    @Test("Closing the panel keeps a pending prompt answerable (clicking a banner closes the panel first)")
    func panelCloseKeepsPrompt() async throws {
        let fake = InertResetUse()
        let (store, service, _) = rig(fake)
        let task = Task { await service.respond(CLIRequest(.reset, account: "codex2")) }
        try await until { store.cliResets.prompts[.codex2] != nil }
        let delegate = AppDelegate(store: ThreadStore(), usageStore: store)
        delegate.popover = NSPopover()
        delegate.popoverWillClose(Notification(name: NSPopover.willCloseNotification, object: delegate.popover))
        #expect(store.cliResets.prompts[.codex2] != nil)
        store.cliResets.respond(.codex2, accepted: false)
        #expect(await task.value.reset?.message == "Declined")
        #expect(await fake.requests.isEmpty)
    }

    @Test("Notification Reset confirms; Not now and dismiss decline; old actions cannot approve a later prompt")
    func notificationActions() async throws {
        for accepted in [false, true] {
            let fake = InertResetUse([CodexResetReport(outcome: .unknown)])
            let (store, service, notices) = rig(fake)
            let task = Task { await service.respond(CLIRequest(.reset, account: "codex")) }
            try await until { !notices.posted.isEmpty }
            let id = try #require(notices.posted.first?.id)
            #expect(await fake.requests.isEmpty)
            #expect(store.cliResets.notificationClick((accepted ? VigilNotification.resetYesClick : VigilNotification.resetNoClick) + id))
            #expect(await task.value.reset?.message == (accepted ? "Reset result unknown; refresh to check" : "Declined"))
            #expect(await fake.requests.count == (accepted ? 1 : 0))
            let next = Task { await service.respond(CLIRequest(.reset, account: "codex")) }
            try await until { store.cliResets.prompts[.codex] != nil }
            #expect(store.cliResets.notificationClick(VigilNotification.resetYesClick + id))
            #expect(await fake.requests.count == (accepted ? 1 : 0))
            #expect(store.cliResets.prompts[.codex] != nil)
            store.cliResets.declinePrompts()
            #expect(await next.value.reset?.message == "Declined")
        }
    }

    @Test("System notification actions map Reset, Not now and dismiss; clicking the body only opens the panel")
    func notificationMapping() {
        for (action, prefix) in [(VigilNotification.resetAction, VigilNotification.resetYesClick),
                                  (VigilNotification.declineResetAction, VigilNotification.resetNoClick),
                                  (UNNotificationDismissActionIdentifier, VigilNotification.resetNoClick)] {
            #expect(SystemNotificationClient.click(category: VigilNotification.bankedResetCategory,
                                                    action: action, id: "prompt", group: nil) == prefix + "prompt")
        }
        #expect(SystemNotificationClient.click(category: VigilNotification.bankedResetCategory,
                    action: UNNotificationDefaultActionIdentifier, id: "prompt", group: nil) == nil)
    }

    @Test("A late Reset click expires instead of consuming")
    func lateClick() async throws {
        let fake = InertResetUse()
        let (store, service, _) = rig(fake)
        let task = Task { await service.respond(CLIRequest(.reset, account: "codex")) }
        try await until { store.cliResets.prompts[.codex] != nil }
        store.cliResets.now = { [now] in now.addingTimeInterval(600) }
        store.cliResets.respond(.codex, accepted: true)
        #expect(await task.value.reset?.message == "No answer in 10 min")
        #expect(await fake.requests.isEmpty)
    }

    @Test("Force off refuses without prompting; force on alone may call B45 and returns its exact outcome")
    func forceSwitch() async {
        let fake = InertResetUse([CodexResetReport(outcome: .noCredit)])
        let (store, service, notices) = rig(fake)
        let off = await service.respond(CLIRequest(.reset, account: "codex2", force: true))
        #expect(off.reset == ResetReport(message: CLIResetController.forceOffText))
        #expect(await fake.requests.isEmpty)
        #expect(notices.posted.isEmpty && store.cliResets.prompts.isEmpty)
        store.cliResets.allowForce = { true }
        let on = await service.respond(CLIRequest(.reset, account: "codex2", force: true))
        #expect(on.reset == ResetReport(message: "No reset available"))
        #expect(await fake.requests.count == 1)
        #expect(notices.posted.isEmpty)
    }

    @Test("Zero and unknown credits, invalid names and Claude never prompt or consume")
    func unavailable() async {
        for resets in [nil, BankedResets(count: 0)] {
            let fake = InertResetUse()
            let (store, service, notices) = rig(fake, resets: resets)
            #expect(await service.respond(CLIRequest(.reset, account: "codex2")).reset?.message == "No reset available")
            for name in [nil, "claude", "claude1", "claude2", "all", "nope"] as [String?] {
                #expect(await service.respond(CLIRequest(.reset, account: name)).error != nil)
            }
            #expect(await fake.requests.isEmpty)
            #expect(notices.posted.isEmpty && store.cliResets.prompts.isEmpty)
        }
    }

    @Test("A changed target at confirmation is never silently retargeted")
    func changedTarget() async throws {
        let fake = InertResetUse()
        let (store, service, _) = rig(fake)
        let task = Task { await service.respond(CLIRequest(.reset, account: "codex")) }
        try await until { store.cliResets.prompts[.codex] != nil }
        store.seedForPreview(.codex, snapshot: BankedResetUseTests().snapshot(BankedResets(count: 0)))
        store.cliResets.respond(.codex, accepted: true)
        #expect(await task.value.reset?.success == false)
        #expect(await fake.requests.isEmpty)
    }

    @Test("Pending reset socket calls leave other requests responsive, with reset-only long timeouts")
    func concurrentSocket() async throws {
        let fake = InertResetUse()
        let (store, service, _) = rig(fake)
        let dir = URL(fileURLWithPath: "/private/tmp/vigil-clireset-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appendingPathComponent("vigil.sock")
        service.start(socketURL: socket)
        defer { service.stop() }
        let client = CLISocketClient(socketURL: socket, timeoutSeconds: 1)
        #expect(client.responseTimeout(for: CLIRequest(.limits)) == 1)
        #expect(client.responseTimeout(for: CLIRequest(.reset)) == 900)
        let reset = Task.detached { try client.send(CLIRequest(.reset, account: "codex")) }
        try await until { store.cliResets.prompts[.codex] != nil }
        let limits = try await Task.detached { try client.send(CLIRequest(.limits)) }.value
        #expect(limits.limits != nil)
        #expect(await fake.requests.isEmpty)
        store.cliResets.respond(.codex, accepted: false)
        #expect(try await reset.value.reset?.message == "Declined")
    }

    @Test("Reset runner validates names and aliases, JSON, exit codes and force-off fixture text")
    func runner() throws {
        let runner = CLIRunnerTests().runner { request in
            #expect(request.command == .reset)
            #expect(request.account == "codex2" || request.account == "codex")
            return CLIResponse(reset: ResetReport(message: request.force == true ? CLIResetController.forceOffText : "Reset used",
                                                   success: request.force != true))
        }
        for name in ["codex", "codex1", "codex2"] { #expect(runner.run(["reset", name]).code == 0) }
        #expect(runner.run(["reset", "claude"]) == CLIResult(stderr: "Claude has no banked resets\n", code: 2))
        #expect(runner.run(["reset", "antigravity"]) == CLIResult(stderr: "Antigravity has no banked resets\n", code: 2))
        #expect(runner.run(["reset"]).stderr == "Name one Codex account\n")
        #expect(runner.run(["reset", "all"]).code == 2)
        #expect(runner.run(["reset", "nope"]).code == 2)
        #expect(runner.run(["reset", "codex2", "--force"]) == CLIResult(stdout: CLIResetController.forceOffText + "\n", code: 1))
        let json = runner.run(["reset", "codex2", "--json"])
        #expect(try CLIJSON.decoder.decode(ResetReport.self, from: Data(json.stdout.utf8)) == ResetReport(message: "Reset used", success: true))
        #expect(CLIRunnerTests().runner(CLIRunnerTests.notRunning).run(["reset", "codex2"]).code == 2)
        #expect(runner.run([]).stderr.contains("vigil reset"))
    }
}
