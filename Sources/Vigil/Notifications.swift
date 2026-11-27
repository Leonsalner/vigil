import AppKit
import Combine
import Foundation
import UserNotifications

/// Whether Vigil may show notifications. `.unavailable` only happens in dev builds without a
/// `Vigil.app` bundle, where the system notification center cannot be used.
public enum NotificationPermission: Equatable, Sendable {
    case notAllowedYet
    case allowed
    case offInSystemSettings
    case unavailable
}

/// Posts and removes notifications. Tests use a fake; the system version is used only inside
/// `Vigil.app`.
@MainActor
public protocol NotificationClient: AnyObject {
    /// Called with the needs-you group id (or nil) when the user clicks a notification.
    var onClick: ((String?) -> Void)? { get set }
    func post(_ notification: VigilNotification)
    func removeDelivered(_ ids: [String])
    func status() async -> NotificationPermission
    /// The only permission request; called from the Allow… button alone.
    func requestAuthorization() async
}

@MainActor
public enum NotificationClients {
    public nonisolated static let bundleID = "com.leon.vigil"

    /// The system client only inside the packaged app; otherwise one that does nothing, so a
    /// bare binary or `swift test` never touches UNUserNotificationCenter.
    public static func make(bundle: Bundle = .main) -> NotificationClient {
        guard isPackagedApp(bundleID: bundle.bundleIdentifier, path: bundle.bundlePath) else {
            return UnavailableNotificationClient()
        }
        return SystemNotificationClient()
    }

    nonisolated static func isPackagedApp(bundleID: String?, path: String) -> Bool {
        bundleID == Self.bundleID && path.hasSuffix(".app")
    }
}

@MainActor
final class UnavailableNotificationClient: NotificationClient {
    var onClick: ((String?) -> Void)?
    func post(_ notification: VigilNotification) {}
    func removeDelivered(_ ids: [String]) {}
    func status() async -> NotificationPermission { .unavailable }
    func requestAuthorization() async {}
}

/// Wraps UNUserNotificationCenter and is its delegate. Banners are silent and keep the default
/// interruption level, so Focus holds them.
@MainActor
final class SystemNotificationClient: NSObject, NotificationClient, UNUserNotificationCenterDelegate {
    var onClick: ((String?) -> Void)?
    private let center = UNUserNotificationCenter.current()

    override init() {
        super.init()
        center.delegate = self
        // Registering a category never asks for permission.
        let cancel = UNNotificationAction(identifier: VigilNotification.cancelSleepAction, title: "Cancel")
        center.setNotificationCategories([UNNotificationCategory(
            identifier: VigilNotification.agentSleepCategory, actions: [cancel], intentIdentifiers: []
        ), UNNotificationCategory(
            identifier: VigilNotification.bankedResetCategory,
            actions: [UNNotificationAction(identifier: VigilNotification.resetAction, title: "Reset"),
                      UNNotificationAction(identifier: VigilNotification.declineResetAction, title: "Not now")],
            intentIdentifiers: [], options: [.customDismissAction]
        )])
    }

    func post(_ notification: VigilNotification) {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = nil
        if let group = notification.groupID { content.userInfo = ["group": group] }
        if let thread = notification.threadID { content.threadIdentifier = thread }
        if let category = notification.categoryID { content.categoryIdentifier = category }
        center.add(UNNotificationRequest(identifier: notification.id, content: content, trigger: nil))
    }

    func removeDelivered(_ ids: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    func status() async -> NotificationPermission {
        await withCheckedContinuation { continuation in
            center.getNotificationSettings { settings in
                let permission: NotificationPermission = switch settings.authorizationStatus {
                case .notDetermined: .notAllowedYet
                case .denied: .offInSystemSettings
                default: .allowed
                }
                continuation.resume(returning: permission)
            }
        }
    }

    func requestAuthorization() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            center.requestAuthorization(options: [.alert]) { _, _ in continuation.resume() }
        }
    }

    /// Vigil is often frontmost while Settings is open; banners still show, never with sound.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let group = Self.click(category: content.categoryIdentifier, action: response.actionIdentifier,
                               id: response.notification.request.identifier, group: content.userInfo["group"] as? String)
        Task { @MainActor [weak self] in self?.onClick?(group) }
        completionHandler()
    }

    nonisolated static func click(category: String, action: String, id: String, group: String?) -> String? {
        if category == VigilNotification.bankedResetCategory, action != UNNotificationDefaultActionIdentifier {
            return (action == VigilNotification.resetAction ? VigilNotification.resetYesClick : VigilNotification.resetNoClick) + id
        }
        return action == VigilNotification.cancelSleepAction ? VigilNotification.cancelSleepClick : group
    }
}

/// The permission shown in Settings › Notifications. Refreshed on init, when Vigil becomes
/// active, when the pane appears and after Allow….
@MainActor
public final class NotificationAccess: ObservableObject {
    @Published public private(set) var permission: NotificationPermission
    let client: NotificationClient
    private var subscription: AnyCancellable?
    private var generation = 0

    public init(client: NotificationClient, initial: NotificationPermission = .notAllowedYet, observesActivation: Bool = true) {
        self.client = client
        permission = initial
        if observesActivation {
            subscription = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                }
        }
        refresh()
    }

    public func refresh() {
        Task { await refreshNow() }
    }

    func refreshNow() async {
        generation += 1
        let mine = generation
        let next = await client.status()
        // A newer refresh started while this one was waiting; its answer wins.
        guard mine == generation else { return }
        if permission != next { permission = next }
    }

    /// The Allow… button. macOS asks once; later calls return the stored answer.
    @discardableResult
    public func allow() -> Task<Void, Never> {
        Task {
            await client.requestAuthorization()
            await refreshNow()
        }
    }
}

/// Watches the stores and posts notifications through the rules (cycle 5). Inputs are coalesced
/// like `MenuBarPresenter`, with a 30 s tick for the hold and expiry windows. A notification is
/// sent only when permission is Allowed and the panel is not shown; otherwise the event still
/// counts as seen.
@MainActor
public final class Notifier {
    public static let tickInterval: TimeInterval = 30

    private let threads: ThreadStore
    private let codex: CodexUsageStore
    private let claude: ClaudeUsageStore
    private let settings: SettingsStore
    private let presentation: PanelPresentation
    private let access: NotificationAccess
    private let client: NotificationClient
    private let now: () -> Date
    private let scheduleTick: Bool
    private var rules: NotificationRules
    private var incidentRules = ProviderIncidentRules()
    private var subscriptions = Set<AnyCancellable>()
    private var tickTimer: Timer?
    private var updateQueued = false
    private var isActive = false
    /// The agent sleep countdown already notified about (or seen while the panel showed).
    private var agentSleepKey: String?

    public init(
        threads: ThreadStore, codex: CodexUsageStore, claude: ClaudeUsageStore, settings: SettingsStore,
        presentation: PanelPresentation, access: NotificationAccess, client: NotificationClient,
        now: @escaping () -> Date = Date.init, scheduleTick: Bool = true
    ) {
        self.threads = threads
        self.codex = codex
        self.claude = claude
        self.settings = settings
        self.presentation = presentation
        self.access = access
        self.client = client
        self.now = now
        self.scheduleTick = scheduleTick
        rules = NotificationRules(notifiedExpiries: settings.notifiedResetExpiries)
    }

    public func start() {
        guard !isActive else { return }
        isActive = true
        let changes: [AnyPublisher<Void, Never>] = [
            threads.$threads.map { _ in () }.eraseToAnyPublisher(),
            threads.$health.map { _ in () }.eraseToAnyPublisher(),
            threads.$hold.map { _ in () }.eraseToAnyPublisher(),
            codex.$rows.map { _ in () }.eraseToAnyPublisher(),
            codex.$enabledAccounts.map { _ in () }.eraseToAnyPublisher(),
            claude.$row.map { _ in () }.eraseToAnyPublisher(),
            claude.$isEnabled.map { _ in () }.eraseToAnyPublisher(),
            claude.$isPausedAfterActivity.map { _ in () }.eraseToAnyPublisher(),
            settings.claude2Store.$row.map { _ in () }.eraseToAnyPublisher(),
            settings.antigravityStore.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            settings.devinStore.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            settings.$devinEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.claude2Store.$isPausedAfterActivity.map { _ in () }.eraseToAnyPublisher(),
            settings.claude2Store.$isEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$notificationsEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyNeedsYou.map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyUsageHigh.map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyUsageThreshold.map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyUsageReset.map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyHoldEnding.map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyResetExpiry.map { _ in () }.eraseToAnyPublisher(),
            threads.$endedTimedHold.map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyHoldEndedAwake.map { _ in () }.eraseToAnyPublisher(),
            settings.providerStatus.$tracker.map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyProviderIncident.map { _ in () }.eraseToAnyPublisher(),
            threads.releaseSleep.$agent.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .sink { [weak self] in self?.requestUpdate() }
            .store(in: &subscriptions)
        // Posted at once, not coalesced, so it still goes out on quit; shown even with the panel open.
        threads.closedLid.$restoreFailed.dropFirst().removeDuplicates()
            .sink { [weak self] failed in self?.restoreFailedChanged(failed) }
            .store(in: &subscriptions)
        if scheduleTick {
            let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
            RunLoop.main.add(timer, forMode: .common)
            tickTimer = timer
        }
        update()
    }

    public func stop() {
        isActive = false
        subscriptions.removeAll()
        tickTimer?.invalidate()
        tickTimer = nil
    }

    /// Queues one update after the current transaction, when every `@Published` value is set.
    public func requestUpdate() {
        guard !updateQueued else { return }
        updateQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateQueued = false
                if self.isActive { self.update() }
            }
        }
    }

    /// One pass of the rules over the current store values.
    public func update() {
        let accounts = [
            MenuBarInputAdapter.account(.codex, codex, nickname: settings.nicknames[.codex]),
            MenuBarInputAdapter.account(.codex2, codex, nickname: settings.nicknames[.codex2]),
            MenuBarInputAdapter.account(claude, nickname: settings.nicknames[.claude]),
            MenuBarInputAdapter.account(settings.claude2Store, nickname: settings.nicknames[.claude2]),
            MenuBarInputAdapter.account(settings.antigravityStore, nickname: settings.nicknames[.antigravity]),
            MenuBarInputAdapter.account(settings.devinStore, nickname: settings.nicknames[.devin], now: now()),
        ]
        let result = rules.evaluate(
            groups: ThreadGroups.attention(threads.threads), healthy: threads.health.isHealthy,
            accounts: accounts, hold: threads.hold, prefs: settings.notificationPrefs, now: now(),
            hiddenAntigravityBucketIDs: settings.antigravityStore.hiddenBucketIDs
        )
        let holdEnded = rules.evaluateHoldEnded(
            threads.endedTimedHold, decision: threads.keepAwakeDecision, prefs: settings.notificationPrefs, now: now(),
            sleepPending: threads.holdEndSleepPending
        )
        let wasIncident = incidentRules.marks
        let incidents = incidentRules.evaluate(
            settings.providerStatus.snapshots, enabled: settings.providerStatus.enabled,
            notify: settings.notificationPrefs.providerIncident
        )
        settings.notifiedResetExpiries = rules.notifiedExpiries
        updateAgentSleep()
        let canPost = settings.notificationsEnabled && access.permission == .allowed && !presentation.isShown
        // A resolved incident's banner goes, unless the recovery banner (same id) replaces it.
        let resolved = StatusProvider.allCases
            .filter { wasIncident[$0] == true && incidentRules.marks[$0] == false }
            .map(ProviderIncidentRules.notificationID)
            .filter { id in !(canPost && incidents.contains { $0.id == id }) }
        let remove = result.remove + resolved
        if !remove.isEmpty { client.removeDelivered(remove) }
        guard canPost else { return }
        result.post.forEach(client.post)
        holdEnded.forEach(client.post)
        incidents.forEach(client.post)
    }

    private func restoreFailedChanged(_ failed: Bool) {
        guard failed else { return client.removeDelivered([VigilNotification.restoreFailed.id]) }
        guard settings.notificationsEnabled, access.permission == .allowed else { return }
        client.post(.restoreFailed)
    }

    /// One notification per countdown, removed when it ends or is cancelled.
    private func updateAgentSleep() {
        let agent = threads.releaseSleep.agent
        guard case .counting(let request, _, let endsAt) = agent.phase else {
            if agentSleepKey != nil { client.removeDelivered(["agent-sleep"]) }
            agentSleepKey = nil
            return
        }
        let key = "\(agent.generation)-\(endsAt.timeIntervalSince1970)"
        guard key != agentSleepKey else { return }
        agentSleepKey = key
        guard settings.notificationsEnabled, access.permission == .allowed, !presentation.isShown else { return }
        client.post(.agentSleep(request))
    }
}
