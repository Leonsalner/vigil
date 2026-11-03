import Foundation
import Testing
@testable import Vigil

private final class MemoryStorage: SettingsStorage {
    static func upgraded() -> MemoryStorage {
        let storage = MemoryStorage()
        storage.values["pollInterval"] = 2.0
        return storage
    }
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

@MainActor
private final class FakeNotificationClient: NotificationClient {
    var onClick: ((String?) -> Void)?
    var permission: NotificationPermission
    var posted: [VigilNotification] = []
    var removed: [String] = []
    var authorizationRequests = 0

    init(permission: NotificationPermission) { self.permission = permission }
    func post(_ notification: VigilNotification) { posted.append(notification) }
    func removeDelivered(_ ids: [String]) { removed += ids }
    func status() async -> NotificationPermission { permission }
    func requestAuthorization() async { authorizationRequests += 1 }
}

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func waiting(_ id: String) -> ThreadSummary {
    ThreadSummary(
        threadId: id, title: "Title \(id)", projectId: nil, projectTitle: "vigil", updatedAt: t0, snoozedUntil: nil,
        isMuted: false, pendingApprovalCount: 1, pendingUserInputCount: 0, hasActionableProposedPlan: false,
        hasRunning: false, runningSince: nil, hasUnknownTurnState: false, state: .waiting, observedStateSince: t0
    )
}

private func working(_ id: String) -> ThreadSummary {
    ThreadSummary(
        threadId: id, title: "Title \(id)", projectId: nil, projectTitle: "vigil", updatedAt: t0, snoozedUntil: nil,
        isMuted: false, pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
        hasRunning: true, runningSince: t0, hasUnknownTurnState: false, state: .working, observedStateSince: t0,
        runtimeStatus: "running"
    )
}

@MainActor
@Suite("Notifier delivery")
struct NotifierTests {
    @MainActor
    private struct Rig {
        let threads: ThreadStore
        let settings: SettingsStore
        let storage: MemoryStorage
        let presentation: PanelPresentation
        let access: NotificationAccess
        let client: FakeNotificationClient
        let notifier: Notifier

        func seed(_ list: [ThreadSummary]) { threads.seedForPreview(threads: list, health: .ok(at: t0), now: t0) }
    }

    private func rig(
        permission: NotificationPermission, storage: MemoryStorage = MemoryStorage.upgraded(),
        closedLid: ClosedLidController = ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
    ) async -> Rig {
        let threads = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(
                create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 }
            )),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: closedLid
        )
        let clock = ContinuousClock()
        let codex = CodexUsageStore(clock: { clock.now }, wallClock: { t0 }, probe: { _ in throw CancellationError() })
        let claude = ClaudeUsageStore(clock: { clock.now }, probe: { throw CancellationError() })
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude)
        let client = FakeNotificationClient(permission: permission)
        let access = NotificationAccess(client: client, observesActivation: false)
        await access.refreshNow()
        let presentation = PanelPresentation()
        let notifier = Notifier(
            threads: threads, codex: codex, claude: claude, settings: settings, presentation: presentation,
            access: access, client: client, now: { t0 }, scheduleTick: false
        )
        return Rig(threads: threads, settings: settings, storage: storage, presentation: presentation,
                   access: access, client: client, notifier: notifier)
    }

    @Test("Posts with the documented id and group once allowed and the panel is hidden")
    func posts() async {
        let r = await rig(permission: .allowed)
        defer { r.threads.stop() }
        r.seed([])
        r.notifier.update()
        r.seed([waiting("a")])
        r.notifier.update()
        #expect(r.client.posted == [VigilNotification(id: "needs-you.a", title: "Title a", body: "vigil · 1 approval", groupID: "a")])
        r.notifier.update()
        #expect(r.client.posted.count == 1)
        r.seed([])
        r.notifier.update()
        #expect(r.client.removed == ["needs-you.a"])
        #expect(r.client.authorizationRequests == 0)
    }

    @Test("Nothing posts before Allowed, and waits seen then are not sent later")
    func notAllowed() async {
        let r = await rig(permission: .notAllowedYet)
        defer { r.threads.stop() }
        #expect(r.access.permission == .notAllowedYet)
        r.seed([])
        r.notifier.update()
        r.seed([waiting("a")])
        r.notifier.update()
        #expect(r.client.posted.isEmpty)
        r.client.permission = .allowed
        await r.access.refreshNow()
        r.notifier.update()
        #expect(r.client.posted.isEmpty)
        #expect(r.client.authorizationRequests == 0)
    }

    @Test("Nothing posts while the panel is shown, and nothing after it closes")
    func panelShown() async {
        let r = await rig(permission: .allowed)
        defer { r.threads.stop() }
        r.seed([])
        r.notifier.update()
        r.presentation.isShown = true
        r.seed([waiting("a")])
        r.notifier.update()
        r.presentation.isShown = false
        r.notifier.update()
        #expect(r.client.posted.isEmpty)
    }

    @Test("A timed hold that ends while agents work posts once when its setting is on")
    func holdEndedAwake() async {
        let r = await rig(permission: .allowed)
        defer { r.threads.stop() }
        r.seed([working("w")])
        r.threads.hold = .until(t0.addingTimeInterval(120))
        r.threads.evaluateKeepAwake(now: t0)
        r.notifier.update()
        r.threads.evaluateKeepAwake(now: t0.addingTimeInterval(120))
        #expect(r.threads.endedTimedHold != nil)
        r.notifier.update()
        #expect(r.client.posted.isEmpty)

        r.settings.notifyHoldEndedAwake = true
        r.threads.hold = .until(t0.addingTimeInterval(180))
        r.threads.evaluateKeepAwake(now: t0.addingTimeInterval(120))
        r.threads.evaluateKeepAwake(now: t0.addingTimeInterval(180))
        r.notifier.update()
        r.notifier.update()
        #expect(r.client.posted.map(\.id) == ["hold-ended-awake"])
        #expect(r.client.posted.first?.body == "Vigil lets the Mac sleep when they stop.")
    }

    @Test("Banked-expiry marks are saved to settings")
    func expiryMarksSaved() async {
        let storage = MemoryStorage()
        storage.values[SettingsStore.Key.notifiedResetExpiries] = ["codex:\(Int(t0.timeIntervalSince1970) - 10)", "codex:\(Int(t0.timeIntervalSince1970) + 10)"]
        let r = await rig(permission: .allowed, storage: storage)
        defer { r.threads.stop() }
        r.notifier.update()
        #expect(r.settings.notifiedResetExpiries == ["codex:\(Int(t0.timeIntervalSince1970) + 10)"])
    }

    @Test("Allow… requests authorization through the client, then refreshes")
    func allow() async {
        let r = await rig(permission: .notAllowedYet)
        defer { r.threads.stop() }
        r.client.permission = .allowed
        await r.access.allow().value
        #expect(r.client.authorizationRequests == 1)
        #expect(r.access.permission == .allowed)
    }

    @Test("The system center is used only inside Vigil.app; tests get the unavailable client")
    func gate() async {
        #expect(NotificationClients.isPackagedApp(bundleID: "com.leon.vigil", path: "/x/dist/Vigil.app"))
        #expect(!NotificationClients.isPackagedApp(bundleID: nil, path: "/x/.build/debug"))
        #expect(!NotificationClients.isPackagedApp(bundleID: "com.leon.vigil", path: "/x/.build/debug"))
        #expect(!NotificationClients.isPackagedApp(bundleID: "com.apple.dt.xctest.tool", path: "/x/Tool.app"))
        let client = NotificationClients.make()
        #expect(client is UnavailableNotificationClient)
        #expect(await client.status() == .unavailable)
    }
}


extension NotifierTests {
    @Test("Master off consumes events without replaying them when enabled")
    func masterOff() async {
        let r = await rig(permission: .allowed)
        defer { r.threads.stop() }
        r.seed([])
        r.notifier.update()
        r.settings.notificationsEnabled = false
        let prefs = r.settings.notificationPrefs
        r.seed([waiting("a")])
        r.notifier.update()
        r.settings.notificationsEnabled = true
        r.notifier.update()
        #expect(r.client.posted.isEmpty)
        #expect(r.settings.notificationPrefs == prefs)
        r.seed([])
        r.notifier.update()
        r.seed([waiting("b")])
        r.notifier.update()
        #expect(r.client.posted.map(\.id) == ["needs-you.b"])
        #expect(r.client.authorizationRequests == 0)
    }
}


extension NotifierTests {
    @Test("Master also suppresses the agent sleep banner without replay")
    func masterSleepBanner() async {
        let r = await rig(permission: .allowed)
        defer { r.threads.stop() }
        r.settings.notificationsEnabled = false
        r.threads.releaseSleep.requestAgentSleep(.init(.now), now: t0)
        r.notifier.update()
        r.settings.notificationsEnabled = true
        r.notifier.update()
        #expect(r.client.posted.isEmpty)
        r.threads.releaseSleep.requestAgentSleep(.init(.now), now: t0)
        r.notifier.update()
        #expect(r.client.posted.map(\.id) == ["agent-sleep"])
    }
}

extension NotifierTests {
    @Test("A failed sleep restore posts once at once, even with the panel shown, and is removed when sleep reads back on")
    func restoreFailed() async {
        var sleepDisabled = "0"
        var stuck = false
        let closedLid = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" { if !stuck { sleepDisabled = arguments.last! }; return (0, Data()) }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        })
        let r = await rig(permission: .allowed, closedLid: closedLid)
        defer { r.notifier.stop(); r.threads.stop() }
        r.notifier.start()
        r.presentation.isShown = true
        closedLid.enabled = true
        closedLid.update(wantsHold: true)
        stuck = true
        closedLid.update(wantsHold: false)
        // Synchronous, so a quit that terminates right after still posts.
        #expect(r.client.posted == [.restoreFailed])
        closedLid.tick()
        closedLid.tick()
        #expect(r.client.posted == [.restoreFailed])
        stuck = false
        closedLid.tick()
        #expect(r.client.removed.contains(VigilNotification.restoreFailed.id))
        r.settings.notificationsEnabled = false
        closedLid.update(wantsHold: true)
        stuck = true
        closedLid.update(wantsHold: false)
        #expect(r.client.posted.count == 1)
    }
}
