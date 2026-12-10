import VigilCLICore
import Combine
import Foundation
import CoreFoundation

/// Key-value storage for settings, so tests can use memory instead of a real defaults domain.
public protocol SettingsStorage: AnyObject {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: SettingsStorage {}

/// Vigil's persisted settings (B18, B24). Values are written to Vigil's own `com.leon.vigil`
/// suite; an Xcode-run bare executable has no bundle identifier, so `.standard` would differ.
/// The keep-awake hold is deliberately not a setting and is never persisted.
///
/// `pollInterval` and `usageCadence` are the configured normal values. The effective values
/// pushed to the stores are slower while low battery mode is active.
@MainActor
public final class SettingsStore: ObservableObject {
    public static let suiteName = "com.leon.vigil"
    public static let availableUsageCadences: [TimeInterval] = [5 * 60, 10 * 60, 15 * 60, 30 * 60]

    enum Key {
        static let panelShortcut = "panelShortcut"
        static let pollInterval = "pollInterval"
        /// Legacy 0.2 key, read once to migrate into `afterAgentsStop` and left in place.
        static let waitingGrace = "waitingGrace"
        static let afterAgentsStop = "afterAgentsStop"
        static let unknownRetry = "unknownRetry"
        static let batteryThreshold = "batteryThreshold"
        static let usageCadence = "usageCadence"
        static let lowBatteryMode = "lowBatteryMode"
        static let lowBatteryPollInterval = "lowBatteryPollInterval"
        static let lowBatteryUsageCadence = "lowBatteryUsageCadence"
        static let lowBatteryGraceCap = "lowBatteryGraceCap"
        static let accountNicknames = "accountNicknames"
        static let menuBarCodexMarker = "menuBarCodexMarker"
        /// Per-account badges; absent key or entry means Default.
        static let menuBarAccountBadges = "menuBarAccountBadges"
        static let menuBarMode = "menuBarMode"
        /// Pre-B43 selection, read only to migrate when `menuBarLimits` is absent; never written.
        static let menuBarUsageItems = "menuBarUsageItems"
        static let menuBarLimits = "menuBarLimits"
        static let menuBarShowUsage = "menuBarShowUsage"
        static let menuBarHideFullLimits = "menuBarHideFullLimits"
        static let menuBarWindowNames = "menuBarWindowNames"
        static let menuBarLabels = "menuBarLabels"
        static let menuBarWaitingCount = "menuBarWaitingCount"
        static let menuBarFiveHourMarker = "menuBarFiveHourMarker"
        static let menuBarWeeklyMarker = "menuBarWeeklyMarker"
        static let menuBarMarkerPosition = "menuBarMarkerPosition"
        static let menuBarMarkerScope = "menuBarMarkerScope"
        static let menuBarHighestAlso = "menuBarHighestAlso"
        static let manualHoldsHonorCutoff = "manualHoldsHonorCutoff"
        static let closedLidProtection = "closedLidProtection"
        static let sleepOnLidClosedRelease = "sleepOnLidClosedRelease"
        static let sleepWhenAgentsFinish = "sleepWhenAgentsFinish"
        static let sleepWhenHoldEnds = "sleepWhenHoldEnds"
        static let cliResetWithoutAsking = "cliResetWithoutAsking"
        static let agentSleep = "agentSleepEnabled"
        static let notificationsEnabled = "notificationsEnabled"
        static let notifyNeedsYou = "notifyNeedsYou"
        static let notifyUsageHigh = "notifyUsageHigh"
        static let notifyUsageThreshold = "notifyUsageThreshold"
        static let notifyUsageReset = "notifyUsageReset"
        static let notifyHoldEnding = "notifyHoldEnding"
        static let notifyResetExpiry = "notifyResetExpiry"
        static let accountDefaultsVersion = "accountDefaultsVersion"
        /// All accounts default off after the one-time legacy migration.
        static let codexEnabled = "codexEnabled"
        static let claudeEnabled = "claudeEnabled"
        /// Second Claude account (B49): off when absent.
        static let claude2Enabled = "claude2Enabled"
        /// Absent means no folder chosen; the account can't be turned on until one is.
        static let claude2ConfigDirectory = "claude2ConfigDirectory"
        /// Second Codex account (CA3).
        static let codex2Enabled = "codex2Enabled"
        /// Absent means no folder chosen; the account can't be turned on until one is.
        static let codex2ConfigDirectory = "codex2ConfigDirectory"
        static let notifyHoldEndedAwake = "notifyHoldEndedAwake"
        static let notifyProviderIncident = "notifyProviderIncident"
        /// LH1: on when absent.
        static let keepUsageHistory = "keepUsageHistory"
        /// Banked-reset expiry notices already shown; state, not a setting.
        static let notifiedResetExpiries = "notifiedResetExpiries"
        /// SU1: 0 while the setup assistant is pending, 1 once finished or skipped.
        static let setupVersion = "setupVersion"

        static let antigravityEnabled = "antigravityEnabled"
        static let antigravityShowGeminiBuckets = "antigravityShowGeminiBuckets"
        static let antigravityShowArgonBuckets = "antigravityShowArgonBuckets"
        static let antigravityShowOtherBuckets = "antigravityShowOtherBuckets"
        static let antigravityShowSharedBuckets = "antigravityShowSharedBuckets"
        static let devinEnabled = "devinEnabled"
        static let holdPresets = "holdPresets"

        static let all: [String] = [
            panelShortcut, pollInterval, waitingGrace, afterAgentsStop, unknownRetry,
            batteryThreshold, usageCadence, lowBatteryMode, lowBatteryPollInterval, lowBatteryUsageCadence,
            lowBatteryGraceCap, accountNicknames, menuBarCodexMarker, menuBarAccountBadges, menuBarMode,
            menuBarUsageItems, menuBarLimits, menuBarShowUsage, menuBarHideFullLimits, menuBarWindowNames, menuBarLabels, menuBarWaitingCount,
            menuBarFiveHourMarker, menuBarWeeklyMarker, menuBarMarkerPosition, menuBarMarkerScope, menuBarHighestAlso, manualHoldsHonorCutoff,
            closedLidProtection, sleepOnLidClosedRelease, sleepWhenAgentsFinish, sleepWhenHoldEnds, agentSleep, cliResetWithoutAsking, notificationsEnabled,
            notifyNeedsYou, notifyUsageHigh, notifyUsageThreshold, notifyUsageReset, notifyHoldEnding,
            notifyResetExpiry, accountDefaultsVersion, codexEnabled, claudeEnabled, claude2Enabled,
            claude2ConfigDirectory, codex2Enabled, codex2ConfigDirectory, notifyHoldEndedAwake, notifyProviderIncident,
            keepUsageHistory, notifiedResetExpiries, setupVersion, antigravityEnabled, antigravityShowOtherBuckets, antigravityShowArgonBuckets, antigravityShowGeminiBuckets, antigravityShowSharedBuckets,
            devinEnabled, holdPresets, "timedHoldPresets", "claudeModelLimits", "menuBarTightestScope",
        ]
    }

    /// The keep-awake menu's timed choices until the user edits them. A saved `timedHoldPresets`
    /// or `claudeModelLimits` from older builds is no longer read and is never removed.
    public static let defaultHoldPresets: [RightNowHold] = [.timed(30 * 60), .timed(60 * 60)]
    public static let maxHoldPresets = 8

    /// The keep-awake menu's timed choices: durations and clock times, kept unique and in menu order.
    @Published public private(set) var holdPresets: [RightNowHold] {
        didSet { storage.set(holdPresets.compactMap(\.stored), forKey: Key.holdPresets) }
    }

    public func canAdd(holdPreset preset: RightNowHold) -> Bool {
        preset.stored != nil && !holdPresets.contains(preset) && holdPresets.count < Self.maxHoldPresets
    }

    public func add(holdPreset preset: RightNowHold) {
        guard canAdd(holdPreset: preset) else { return }
        holdPresets = (holdPresets + [preset]).sorted { $0.presetOrder < $1.presetOrder }
    }

    public func remove(holdPreset preset: RightNowHold) {
        holdPresets.removeAll { $0 == preset }
    }

    static func loadHoldPresets(_ value: Any?) -> [RightNowHold] {
        guard let saved = value as? [Any] else { return defaultHoldPresets }
        var presets: [RightNowHold] = []
        for case let text as String in saved {
            if let preset = RightNowHold(stored: text), !presets.contains(preset) { presets.append(preset) }
        }
        return Array(presets.sorted { $0.presetOrder < $1.presetOrder }.prefix(maxHoldPresets))
    }

    @Published public var cliResetWithoutAsking: Bool {
        didSet { storage.set(cliResetWithoutAsking, forKey: Key.cliResetWithoutAsking) }
    }

    @Published public var panelShortcut: PanelShortcut? {
        didSet { storage.set(panelShortcut?.storageValue, forKey: Key.panelShortcut) }
    }
    @Published public var shortcutStatus: PanelShortcutStatus = .off

    @Published public var pollInterval: TimeInterval {
        didSet { storage.set(pollInterval, forKey: Key.pollInterval); applyEffectiveCadences() }
    }
    @Published public var afterAgentsStop: TimeInterval {
        didSet { threadStore.afterAgentsStop = afterAgentsStop; storage.set(afterAgentsStop, forKey: Key.afterAgentsStop) }
    }
    @Published public var unknownRetry: TimeInterval {
        didSet { threadStore.unknownRetry = unknownRetry; storage.set(unknownRetry, forKey: Key.unknownRetry) }
    }
    @Published public var batteryThreshold: Int {
        didSet { threadStore.batteryThreshold = batteryThreshold; storage.set(batteryThreshold, forKey: Key.batteryThreshold) }
    }
    /// Off by default: manual and timed holds bypass the cutoff (CL2).
    @Published public var manualHoldsHonorCutoff: Bool {
        didSet {
            threadStore.manualHoldsHonorCutoff = manualHoldsHonorCutoff
            storage.set(manualHoldsHonorCutoff, forKey: Key.manualHoldsHonorCutoff)
        }
    }
    /// The closed-lid capability opt-in (CL1). Off when absent; enabling it never installs,
    /// elevates or changes a power setting by itself.
    @Published public var closedLidProtection: Bool {
        didSet {
            threadStore.closedLid.enabled = closedLidProtection
            storage.set(closedLidProtection, forKey: Key.closedLidProtection)
        }
    }
    /// CL6: on by default; only acts while closed-lid protection is on.
    @Published public var sleepOnLidClosedRelease: Bool {
        didSet {
            threadStore.releaseSleepEnabled = sleepOnLidClosedRelease
            storage.set(sleepOnLidClosedRelease, forKey: Key.sleepOnLidClosedRelease)
        }
    }
    /// PS1: off by default; lid-open demand sleep after finished work.
    @Published public var sleepWhenAgentsFinish: Bool {
        didSet {
            threadStore.afterWorkSleepEnabled = sleepWhenAgentsFinish
            storage.set(sleepWhenAgentsFinish, forKey: Key.sleepWhenAgentsFinish)
        }
    }
    /// PS1a: off by default; sleep when a timed hold ends (`vigil hold --sleep|--no-sleep` overrides it).
    @Published public var sleepWhenHoldEnds: Bool {
        didSet {
            threadStore.holdEndSleepEnabled = sleepWhenHoldEnds
            storage.set(sleepWhenHoldEnds, forKey: Key.sleepWhenHoldEnds)
        }
    }
    /// 1.1 phase 2: off by default; `vigil sleep` is refused while off.
    @Published public var agentSleep: Bool {
        didSet {
            threadStore.agentSleepEnabled = agentSleep
            storage.set(agentSleep, forKey: Key.agentSleep)
        }
    }
    @Published public var usageCadence: TimeInterval {
        didSet { storage.set(usageCadence, forKey: Key.usageCadence); applyEffectiveCadences() }
    }
    @Published public var lowBatteryMode: LowBatteryMode {
        didSet {
            storage.set(lowBatteryMode.storageValue, forKey: Key.lowBatteryMode)
            threadStore.lowBatteryMode = lowBatteryMode
            applyEffectiveCadences()
        }
    }
    @Published public var lowBatteryPollInterval: TimeInterval {
        didSet { storage.set(lowBatteryPollInterval, forKey: Key.lowBatteryPollInterval); applyEffectiveCadences() }
    }
    @Published public var lowBatteryUsageCadence: TimeInterval {
        didSet { storage.set(lowBatteryUsageCadence, forKey: Key.lowBatteryUsageCadence); applyEffectiveCadences() }
    }
    @Published public var lowBatteryGraceCap: TimeInterval {
        didSet {
            threadStore.lowBatteryGraceCap = lowBatteryGraceCap
            storage.set(lowBatteryGraceCap, forKey: Key.lowBatteryGraceCap)
        }
    }
    @Published public var menuBarCodexMarker: MenuBarCodexMarker {
        didSet { storage.set(menuBarCodexMarker.rawValue, forKey: Key.menuBarCodexMarker) }
    }
    /// Accounts without an entry use Default; the key is removed once every badge is Default.
    @Published public private(set) var menuBarAccountBadges: [AccountRef: MenuBarAccountBadge]
    @Published public var menuBarMode: MenuBarMode {
        didSet { storage.set(menuBarMode.rawValue, forKey: Key.menuBarMode) }
    }
    /// Ticked menu-bar limits and their rules; an empty selection is valid.
    @Published public var menuBarLimits: MenuBarLimit.Selection {
        didSet { storage.set(MenuBarLimit.storageValue(menuBarLimits), forKey: Key.menuBarLimits) }
    }
    @Published public var menuBarShowUsage: MenuBarShowUsage {
        didSet { storage.set(menuBarShowUsage.rawValue, forKey: Key.menuBarShowUsage) }
    }
    @Published public var menuBarHideFullLimits: Bool {
        didSet { storage.set(menuBarHideFullLimits, forKey: Key.menuBarHideFullLimits) }
    }
    @Published public var menuBarWindowNames: MenuBarWindowNames {
        didSet { storage.set(menuBarWindowNames.rawValue, forKey: Key.menuBarWindowNames) }
    }
    @Published public var menuBarLabels: MenuBarLabelStyle {
        didSet { storage.set(menuBarLabels.rawValue, forKey: Key.menuBarLabels) }
    }
    @Published public var menuBarWaitingCount: MenuBarWaitingCount {
        didSet { storage.set(menuBarWaitingCount.rawValue, forKey: Key.menuBarWaitingCount) }
    }
    @Published public var menuBarFiveHourMarker: Bool {
        didSet { storage.set(menuBarFiveHourMarker, forKey: Key.menuBarFiveHourMarker) }
    }
    @Published public var menuBarWeeklyMarker: Bool {
        didSet { storage.set(menuBarWeeklyMarker, forKey: Key.menuBarWeeklyMarker) }
    }
    @Published public var menuBarMarkerScope: MenuBarMarkerScope {
        didSet { storage.set(menuBarMarkerScope.rawValue, forKey: Key.menuBarMarkerScope) }
    }
    @Published public var menuBarMarkerPosition: MenuBarMarkerPosition {
        didSet { storage.set(menuBarMarkerPosition.rawValue, forKey: Key.menuBarMarkerPosition) }
    }
    /// With Highest used, which other limits also show ("Also show others"); absent means `.nothingElse`.
    @Published public var menuBarHighestAlso: MenuBarHighestAlso {
        didSet { storage.set(menuBarHighestAlso.rawValue, forKey: Key.menuBarHighestAlso) }
    }
    @Published public var notificationsEnabled: Bool {
        didSet { storage.set(notificationsEnabled, forKey: Key.notificationsEnabled) }
    }
    @Published public var notifyNeedsYou: Bool {
        didSet { storage.set(notifyNeedsYou, forKey: Key.notifyNeedsYou) }
    }
    @Published public var notifyUsageHigh: Bool {
        didSet { storage.set(notifyUsageHigh, forKey: Key.notifyUsageHigh) }
    }
    /// Percent used that counts as high; one of `NotificationPrefs.availableThresholds`.
    @Published public var notifyUsageThreshold: Int {
        didSet { storage.set(notifyUsageThreshold, forKey: Key.notifyUsageThreshold) }
    }
    @Published public var notifyUsageReset: Bool {
        didSet { storage.set(notifyUsageReset, forKey: Key.notifyUsageReset) }
    }
    @Published public var notifyHoldEnding: Bool {
        didSet { storage.set(notifyHoldEnding, forKey: Key.notifyHoldEnding) }
    }
    @Published public var notifyResetExpiry: Bool {
        didSet { storage.set(notifyResetExpiry, forKey: Key.notifyResetExpiry) }
    }
    @Published public var notifyHoldEndedAwake: Bool {
        didSet { storage.set(notifyHoldEndedAwake, forKey: Key.notifyHoldEndedAwake) }
    }
    /// Provider incidents and recoveries (PI1).
    @Published public var notifyProviderIncident: Bool {
        didSet { storage.set(notifyProviderIncident, forKey: Key.notifyProviderIncident) }
    }
    /// LH1: off stops collecting long usage history; it never deletes it.
    @Published public var keepUsageHistory: Bool {
        didSet {
            storage.set(keepUsageHistory, forKey: Key.keepUsageHistory)
            for history in usageHistories { history.isEnabled = keepUsageHistory }
        }
    }
    /// Banked-reset expiry marks (`<account>:<epochSeconds>`) so a relaunch never repeats one.
    /// The key is removed once no mark remains.
    public var notifiedResetExpiries: Set<String> {
        didSet {
            guard notifiedResetExpiries != oldValue else { return }
            storage.set(notifiedResetExpiries.isEmpty ? nil : notifiedResetExpiries.sorted(), forKey: Key.notifiedResetExpiries)
        }
    }
    /// First Codex account (CA3). Off stops and clears its row; on probes it again.
    @Published public var codexEnabled: Bool {
        didSet {
            guard codexEnabled != oldValue else { return }
            storage.set(codexEnabled, forKey: Key.codexEnabled)
            codexStore.setEnabled(codexEnabled, for: .codex)
        }
    }
    /// First Claude account (CA3). Turning it on starts its store; off stops and clears it.
    @Published public var claudeEnabled: Bool {
        didSet {
            guard claudeEnabled != oldValue else { return }
            storage.set(claudeEnabled, forKey: Key.claudeEnabled)
            claudeStore.setEnabled(claudeEnabled)
            if claudeEnabled { claudeStore.start() }
        }
    }
    /// Second Claude account (B49). Turning it on starts its store; off stops and clears it.
    @Published public var claude2Enabled: Bool {
        didSet {
            guard claude2Enabled != oldValue else { return }
            storage.set(claude2Enabled, forKey: Key.claude2Enabled)
            claude2Store.setEnabled(claude2Enabled)
            guard claude2Enabled else { return }
            // Counts in the readout like codex2: tick its 5-hour unless a claude2 limit is saved.
            if !menuBarLimits.keys.contains(where: { $0.account == .claude2 }) {
                menuBarLimits.updateValue(nil, forKey: MenuBarLimit(.claude2, .window(.fiveHour)))
            }
            claude2Store.start()
        }
    }
    @Published public var antigravityEnabled: Bool {
        didSet {
            guard antigravityEnabled != oldValue else { return }
            storage.set(antigravityEnabled, forKey: Key.antigravityEnabled)
            antigravityStore.setEnabled(antigravityEnabled)
            if antigravityEnabled {
                if !menuBarLimits.keys.contains(where: { $0.account == .antigravity }) {
                    menuBarLimits.updateValue(nil, forKey: initialAntigravityLimit)
                }
                antigravityStore.start()
            }
        }
    }
    @Published public var devinEnabled: Bool {
        didSet {
            guard devinEnabled != oldValue else { return }
            storage.set(devinEnabled, forKey: Key.devinEnabled)
            devinStore.setEnabled(devinEnabled)
            guard devinEnabled else { return }
            if !menuBarLimits.keys.contains(where: { $0.account == .devin }) {
                menuBarLimits.updateValue(nil, forKey: MenuBarLimit(.devin, .window(.weekly)))
            }
            devinStore.start()
        }
    }
    @Published public var antigravityShowGeminiBuckets: Bool {
        didSet { storage.set(antigravityShowGeminiBuckets, forKey: Key.antigravityShowGeminiBuckets); applyAntigravityVisibility() }
    }
    @Published public var antigravityShowArgonBuckets: Bool {
        didSet { storage.set(antigravityShowArgonBuckets, forKey: Key.antigravityShowArgonBuckets); applyAntigravityVisibility() }
    }
    @Published public var antigravityShowOtherBuckets: Bool {
        didSet { storage.set(antigravityShowOtherBuckets, forKey: Key.antigravityShowOtherBuckets); applyAntigravityVisibility() }
    }
    @Published public var antigravityShowSharedBuckets: Bool {
        didSet {
            storage.set(antigravityShowSharedBuckets, forKey: Key.antigravityShowSharedBuckets)
            applyAntigravityVisibility()
        }
    }

    /// The second account's folder as shown, e.g. `~/.claude-work`; a valid `Claude2Folder`, or nil
    /// when none is chosen.
    @Published public private(set) var claude2Folder: String?
    /// Second Codex account (CA3). Off stops and clears its row; on probes it again.
    @Published public var codex2Enabled: Bool {
        didSet {
            guard codex2Enabled != oldValue else { return }
            storage.set(codex2Enabled, forKey: Key.codex2Enabled)
            codexStore.setCodex2Enabled(codex2Enabled)
        }
    }
    /// The second Codex account's folder as shown, e.g. `~/.codex-work`; a valid `AccountFolder`, or
    /// nil when none is chosen.
    @Published public private(set) var codex2Folder: String?
    /// SU1: the setup assistant still opens on launch (a fresh install that hasn't finished it).
    @Published public private(set) var setupPending: Bool
    /// Optional account nicknames, typed by the user in Settings › Accounts.
    @Published public private(set) var nicknames: [AccountRef: String]

    private let storage: SettingsStorage
    let threadStore: ThreadStore
    public var closedLid: ClosedLidController { threadStore.closedLid }
    let codexStore: CodexUsageStore
    let claudeStore: ClaudeUsageStore
    public let antigravityStore: AntigravityUsageStore
    public let devinStore: DevinUsageStore
    public let claude2Store: ClaudeUsageStore
    /// Provider status pages (PI1); inert unless the app injects the live store.
    public let providerStatus: ProviderStatusStore
    let userHome: URL
    private var lowBatteryActiveSubscription: AnyCancellable?
    private var providerStatusSubscription: AnyCancellable?

    /// Loads stored values, falling back to each default when a value is missing or not one of
    /// the offered options, and pushes them into the stores before they start.
    public init(
        storage: SettingsStorage? = nil,
        threadStore: ThreadStore,
        codexStore: CodexUsageStore,
        claudeStore: ClaudeUsageStore,
        claude2Store: ClaudeUsageStore? = nil,
        antigravityStore: AntigravityUsageStore? = nil,
        devinStore: DevinUsageStore? = nil,
        providerStatus: ProviderStatusStore? = nil,
        userHome: URL? = nil
    ) {
        let storage = storage ?? UserDefaults(suiteName: Self.suiteName) ?? .standard
        // Taken before anything below writes, so every migration sees what was saved before this launch.
        let hadSavedSettings = Key.all.contains { storage.object(forKey: $0) != nil }
        self.storage = storage
        self.threadStore = threadStore
        self.codexStore = codexStore
        self.claudeStore = claudeStore
        // Without an injected store (tests), the second account can never launch anything.
        self.claude2Store = claude2Store ?? ClaudeUsageStore(
            account: .claude2, clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.executableUnavailable }
        )
        self.antigravityStore = antigravityStore ?? AntigravityUsageStore(clock: { ContinuousClock.now }, probe: { throw AntigravityUsageError.executableUnavailable })
        self.devinStore = devinStore ?? DevinUsageStore(read: { _ in .notSetUp })
        self.providerStatus = providerStatus ?? ProviderStatusStore()
        let userHome = userHome ?? URL(fileURLWithPath: realUserHome(fallback: FileManager.default.homeDirectoryForCurrentUser))
        self.userHome = userHome

        func stored<T: Equatable>(_ key: String, _ options: [T]) -> T? {
            guard let value = storage.object(forKey: key) as? T, options.contains(value) else { return nil }
            return value
        }
        func load<T: Equatable>(_ key: String, _ options: [T], default fallback: T) -> T {
            stored(key, options) ?? fallback
        }
        panelShortcut = PanelShortcut.load(storage.object(forKey: Key.panelShortcut))
        pollInterval = load(Key.pollInterval, ThreadStore.availableIntervals, default: 10)
        if let value = stored(Key.afterAgentsStop, ThreadStore.availableAfterAgentsStop) {
            afterAgentsStop = value
        } else if let legacy = stored(Key.waitingGrace, ThreadStore.availableAfterAgentsStop) {
            afterAgentsStop = legacy
            storage.set(legacy, forKey: Key.afterAgentsStop)
        } else {
            afterAgentsStop = 5 * 60
        }
        unknownRetry = load(Key.unknownRetry, ThreadStore.availableUnknownRetry, default: 10 * 60)
        batteryThreshold = load(Key.batteryThreshold, ThreadStore.availableBatteryThresholds, default: 20)
        manualHoldsHonorCutoff = load(Key.manualHoldsHonorCutoff, [false, true], default: false)
        closedLidProtection = load(Key.closedLidProtection, [false, true], default: false)
        sleepOnLidClosedRelease = load(Key.sleepOnLidClosedRelease, [false, true], default: true)
        sleepWhenAgentsFinish = load(Key.sleepWhenAgentsFinish, [false, true], default: false)
        sleepWhenHoldEnds = load(Key.sleepWhenHoldEnds, [false, true], default: false)
        cliResetWithoutAsking = load(Key.cliResetWithoutAsking, [false, true], default: false)
        agentSleep = load(Key.agentSleep, [false, true], default: false)
        usageCadence = load(Key.usageCadence, Self.availableUsageCadences, default: 5 * 60)
        lowBatteryMode = (storage.object(forKey: Key.lowBatteryMode) as? String)
            .flatMap(LowBatteryMode.init(storageValue:)) ?? .defaultMode
        let defaults = LowBatteryCustom.defaults
        lowBatteryPollInterval = load(Key.lowBatteryPollInterval, LowBatteryCustom.availablePollIntervals, default: defaults.pollInterval)
        lowBatteryUsageCadence = load(Key.lowBatteryUsageCadence, LowBatteryCustom.availableUsageCadences, default: defaults.usageCadence)
        lowBatteryGraceCap = load(Key.lowBatteryGraceCap, LowBatteryCustom.availableGraceCaps, default: defaults.graceCap)
        nicknames = Self.loadNicknames(storage.object(forKey: Key.accountNicknames))
        func storedRaw<T: RawRepresentable>(_ key: String, default fallback: T) -> T where T.RawValue == String {
            (storage.object(forKey: key) as? String).flatMap { T(rawValue: $0) } ?? fallback
        }
        menuBarCodexMarker = storedRaw(Key.menuBarCodexMarker, default: MenuBarCodexMarker.defaultValue)
        menuBarAccountBadges = MenuBarAccountBadge.load(storage.object(forKey: Key.menuBarAccountBadges))
        menuBarMode = storedRaw(Key.menuBarMode, default: MenuBarMode.defaultValue)
        menuBarLimits = MenuBarLimit.load(storage.object(forKey: Key.menuBarLimits))
            ?? MenuBarLimit.migrate(storage.object(forKey: Key.menuBarUsageItems))
        menuBarShowUsage = storedRaw(Key.menuBarShowUsage, default: MenuBarShowUsage.defaultValue)
        menuBarHideFullLimits = load(Key.menuBarHideFullLimits, [false, true], default: false)
        menuBarWindowNames = storedRaw(Key.menuBarWindowNames, default: MenuBarWindowNames.whenAmbiguous)
        menuBarLabels = storedRaw(Key.menuBarLabels, default: MenuBarLabelStyle.defaultValue)
        menuBarWaitingCount = storedRaw(Key.menuBarWaitingCount, default: MenuBarWaitingCount.defaultValue)
        menuBarFiveHourMarker = MenuBarLimitMarker.load(storage.object(forKey: Key.menuBarFiveHourMarker),
            default: MenuBarLimitMarker.fiveHourDefault)
        menuBarWeeklyMarker = MenuBarLimitMarker.load(storage.object(forKey: Key.menuBarWeeklyMarker),
            default: MenuBarLimitMarker.weeklyDefault)
        menuBarMarkerScope = storedRaw(Key.menuBarMarkerScope, default: MenuBarMarkerScope.defaultValue)
        menuBarMarkerPosition = storedRaw(Key.menuBarMarkerPosition, default: MenuBarMarkerPosition.defaultValue)
        menuBarHighestAlso = storedRaw(Key.menuBarHighestAlso, default: MenuBarHighestAlso.defaultValue)
        notificationsEnabled = load(Key.notificationsEnabled, [false, true], default: true)
        let notifyDefaults = NotificationPrefs()
        notifyNeedsYou = load(Key.notifyNeedsYou, [false, true], default: notifyDefaults.needsYou)
        notifyUsageHigh = load(Key.notifyUsageHigh, [false, true], default: notifyDefaults.usageHigh)
        notifyUsageThreshold = load(Key.notifyUsageThreshold, NotificationPrefs.availableThresholds, default: notifyDefaults.usageThreshold)
        notifyUsageReset = load(Key.notifyUsageReset, [false, true], default: notifyDefaults.usageReset)
        notifyHoldEnding = load(Key.notifyHoldEnding, [false, true], default: notifyDefaults.holdEnding)
        notifyResetExpiry = load(Key.notifyResetExpiry, [false, true], default: notifyDefaults.resetExpiry)
        notifyHoldEndedAwake = load(Key.notifyHoldEndedAwake, [false, true], default: notifyDefaults.holdEndedAwake)
        notifyProviderIncident = load(Key.notifyProviderIncident, [false, true], default: notifyDefaults.providerIncident)
        keepUsageHistory = load(Key.keepUsageHistory, [false, true], default: true)
        holdPresets = Self.loadHoldPresets(storage.object(forKey: Key.holdPresets))
        notifiedResetExpiries = Set((storage.object(forKey: Key.notifiedResetExpiries) as? [Any] ?? []).compactMap { $0 as? String })
        let accountDefaultsVersion = storage.object(forKey: Key.accountDefaultsVersion) as? Int ?? 0
        if accountDefaultsVersion < 1 {
            for (key, legacy) in [(Key.codexEnabled, true), (Key.codex2Enabled, true),
                                  (Key.claudeEnabled, true), (Key.claude2Enabled, false)] {
                if storage.object(forKey: key) as? Bool == nil {
                    storage.set(hadSavedSettings ? legacy : false, forKey: key)
                }
            }
        }
        if accountDefaultsVersion < 2 {
            // Earlier builds used these folders when none was saved; an upgrade keeps them once.
            if hadSavedSettings {
                for (key, folder) in [(Key.codex2ConfigDirectory, "~/.codex-secondary"), (Key.claude2ConfigDirectory, "~/.claude-alt")]
                where storage.object(forKey: key) == nil {
                    storage.set(folder, forKey: key)
                }
            }
            storage.set(2, forKey: Key.accountDefaultsVersion)
        }
        codexEnabled = load(Key.codexEnabled, [false, true], default: false)
        claudeEnabled = load(Key.claudeEnabled, [false, true], default: false)
        antigravityEnabled = load(Key.antigravityEnabled, [false, true], default: false)
        antigravityShowGeminiBuckets = load(Key.antigravityShowGeminiBuckets, [false, true], default: true)
        antigravityShowArgonBuckets = load(Key.antigravityShowArgonBuckets, [false, true], default: true)
        antigravityShowOtherBuckets = load(Key.antigravityShowOtherBuckets, [false, true], default: true)
        antigravityShowSharedBuckets = load(Key.antigravityShowSharedBuckets, [false, true], default: false)
        devinEnabled = load(Key.devinEnabled, [false, true], default: false)
        claude2Enabled = load(Key.claude2Enabled, [false, true], default: false)
        claude2Folder = (storage.object(forKey: Key.claude2ConfigDirectory) as? String)
            .flatMap { try? Claude2Folder.validate($0, userHome: userHome).text }
        // SU1: a fresh install shows the setup assistant; an upgrade never sees it uninvited.
        if storage.object(forKey: Key.setupVersion) == nil {
            storage.set(hadSavedSettings ? 1 : 0, forKey: Key.setupVersion)
        }
        setupPending = storage.object(forKey: Key.setupVersion) as? Int == 0
        codex2Enabled = load(Key.codex2Enabled, [false, true], default: false)
        codex2Folder = (storage.object(forKey: Key.codex2ConfigDirectory) as? String)
            .flatMap { try? AccountFolder.validate($0, provider: .codex, userHome: userHome).text }

        threadStore.afterAgentsStop = afterAgentsStop
        threadStore.unknownRetry = unknownRetry
        threadStore.batteryThreshold = batteryThreshold
        threadStore.manualHoldsHonorCutoff = manualHoldsHonorCutoff
        threadStore.closedLid.enabled = closedLidProtection
        threadStore.releaseSleepEnabled = sleepOnLidClosedRelease
        threadStore.afterWorkSleepEnabled = sleepWhenAgentsFinish
        threadStore.holdEndSleepEnabled = sleepWhenHoldEnds
        threadStore.agentSleepEnabled = agentSleep
        threadStore.lowBatteryGraceCap = lowBatteryGraceCap
        threadStore.lowBatteryMode = lowBatteryMode
        self.codexStore.setEnabled(codexEnabled, for: .codex)
        self.antigravityStore.setEnabled(antigravityEnabled)
        applyAntigravityVisibility()
        self.devinStore.setEnabled(devinEnabled)
        self.claudeStore.setEnabled(claudeEnabled)
        self.claude2Store.configDirectory = claude2FolderURL
        self.claude2Store.setEnabled(claude2Enabled)
        self.codexStore.codex2Home.url = codex2FolderURL
        self.codexStore.setCodex2Enabled(codex2Enabled)
        for history in usageHistories { history.isEnabled = keepUsageHistory }
        applyEffectiveCadences()
        // @Published delivers the new value before the property changes, so pass it through.
        lowBatteryActiveSubscription = threadStore.$lowBatteryActive
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] active in
                self?.applyEffectiveCadences(active: active)
            }
        // A provider's status is checked only while one of its accounts is on.
        providerStatusSubscription = Publishers.CombineLatest4($codexEnabled, $codex2Enabled, $claudeEnabled, $claude2Enabled)
            .sink { [providerStatus = self.providerStatus] codex, codex2, claude, claude2 in
                providerStatus.setEnabled(.openAI, codex || codex2)
                providerStatus.setEnabled(.anthropic, claude || claude2)
            }
    }

    /// Done, Skip setup or closing the setup window: never opens on its own again.
    public func markSetupDone() {
        guard setupPending else { return }
        storage.set(1, forKey: Key.setupVersion)
        setupPending = false
    }

    public var lowBatteryCustom: LowBatteryCustom {
        LowBatteryCustom(
            pollInterval: lowBatteryPollInterval,
            usageCadence: lowBatteryUsageCadence,
            graceCap: lowBatteryGraceCap
        )
    }

    /// Options › Restore Defaults: the three detail values only; the mode stays. Applies immediately.
    public func restoreLowBatteryDetailDefaults() {
        let defaults = LowBatteryCustom.defaults
        lowBatteryPollInterval = defaults.pollInterval
        lowBatteryUsageCadence = defaults.usageCadence
        lowBatteryGraceCap = defaults.graceCap
    }

    public var menuBarPreferences: MenuBarPreferences {
        MenuBarPreferences(
            mode: menuBarMode, limits: menuBarLimits.filter { limit, _ in
                guard limit.account == .antigravity, case .window(.bucket(let id)) = limit.kind else { return true }
                guard antigravityStore.isBucketVisible(id: id) else { return false }
                if antigravityStore.group(for: id) == .argon {
                    return antigravityStore.visibleBuckets.contains { $0.id == id }
                }
                return true
            }, showUsage: menuBarShowUsage, hideFullLimits: menuBarHideFullLimits,
            labels: menuBarLabels, windowNames: menuBarWindowNames, waitingCount: menuBarWaitingCount,
            codexMarker: menuBarCodexMarker, badges: menuBarAccountBadges,
            fiveHourMarker: menuBarFiveHourMarker, weeklyMarker: menuBarWeeklyMarker,
            markerPosition: menuBarMarkerPosition, markerScope: menuBarMarkerScope, highestAlso: menuBarHighestAlso
        )
    }

    private func applyAntigravityVisibility() {
        antigravityStore.visibility = .init(gemini: antigravityShowGeminiBuckets, argon: antigravityShowArgonBuckets,
                                           shared: antigravityShowSharedBuckets, other: antigravityShowOtherBuckets)
    }
    private var initialAntigravityLimit: MenuBarLimit {
        if let bucket = antigravityStore.visibleBuckets.first(where: { $0.window != nil }) {
            return .init(.antigravity, .window(bucket.kind))
        }
        for id in ["gemini-5h", "3p-5h"] where antigravityStore.isBucketVisible(id: id) {
            return .init(.antigravity, .window(.bucket(id)))
        }
        return .init(.antigravity, .highest)
    }

    public var notificationPrefs: NotificationPrefs {
        NotificationPrefs(
            needsYou: notifyNeedsYou, usageHigh: notifyUsageHigh, usageThreshold: notifyUsageThreshold,
            usageReset: notifyUsageReset, holdEnding: notifyHoldEnding, resetExpiry: notifyResetExpiry,
            holdEndedAwake: notifyHoldEndedAwake, providerIncident: notifyProviderIncident
        )
    }

    /// Ticks or unticks one limit. Unticking drops its rule; ticking again uses Show usage.
    public func toggle(_ limit: MenuBarLimit) {
        if menuBarLimits.keys.contains(limit) { menuBarLimits.removeValue(forKey: limit) }
        else { menuBarLimits.updateValue(nil, forKey: limit) }
    }

    /// An inline rule: nil means "use Show usage". Only selected limits have a rule.
    public func setRule(_ rule: MenuBarShowUsage?, for limit: MenuBarLimit) {
        guard menuBarLimits.keys.contains(limit) else { return }
        menuBarLimits.updateValue(rule, forKey: limit)
    }

    /// The second account's folder as an absolute path (`~` expanded, symlinks kept); nil when
    /// none is chosen.
    public var claude2FolderURL: URL? {
        claude2Folder.flatMap { try? Claude2Folder.validate($0, userHome: userHome).url }
    }

    /// Commits an edited folder. An invalid entry is rejected and the saved folder stays. A
    /// changed folder clears the second account's row; a running store probes it next.
    @discardableResult
    public func setClaude2Folder(_ text: String) -> Claude2Folder.Problem? {
        let folder: AccountFolder
        do { folder = try Claude2Folder.validate(text, userHome: userHome) }
        catch let problem as Claude2Folder.Problem { return problem }
        catch { return .empty }
        guard folder.text != claude2Folder else { return nil }
        storage.set(folder.text, forKey: Key.claude2ConfigDirectory)
        claude2Folder = folder.text
        claude2Store.configDirectory = folder.url
        claude2Store.reset()
        return nil
    }

    /// The second Codex account's folder as an absolute path (`~` expanded, symlinks kept); nil
    /// when none is chosen.
    public var codex2FolderURL: URL? {
        codex2Folder.flatMap { try? AccountFolder.validate($0, provider: .codex, userHome: userHome).url }
    }

    /// Commits an edited Codex 2 folder. An invalid entry is rejected and the saved folder stays.
    /// A changed folder clears the account's row; a running store probes it next.
    @discardableResult
    public func setCodex2Folder(_ text: String) -> AccountFolder.Problem? {
        let folder: AccountFolder
        do { folder = try AccountFolder.validate(text, provider: .codex, userHome: userHome) }
        catch let problem as AccountFolder.Problem { return problem }
        catch { return .empty }
        guard folder.text != codex2Folder else { return nil }
        storage.set(folder.text, forKey: Key.codex2ConfigDirectory)
        codex2Folder = folder.text
        codexStore.codex2Home.url = folder.url
        codexStore.resetCodex2()
        return nil
    }

    /// Sets one account's badge; Default removes its entry. Invalid text or symbols are Default.
    public func setBadge(_ badge: MenuBarAccountBadge, for account: AccountRef) {
        var badge = badge
        if case .text(let raw) = badge { badge = MenuBarAccountBadge.normalizedText(raw).map { .text($0) } ?? .default }
        if case .symbol(let name) = badge, !MenuBarAccountBadge.isValidSymbol(name) { badge = .default }
        let current = menuBarAccountBadges[account] ?? .default
        guard badge != current else { return }
        if badge == .default { menuBarAccountBadges.removeValue(forKey: account) } else { menuBarAccountBadges[account] = badge }
        storage.set(MenuBarAccountBadge.storageValue(menuBarAccountBadges), forKey: Key.menuBarAccountBadges)
    }

    /// The account's header label: its default name, or the provider and nickname.
    public func label(for account: AccountRef) -> String {
        AccountNickname.headerLabel(for: account, nickname: nicknames[account])
    }

    /// Whether an account's on/off setting is on (CA3).
    public func isEnabled(_ account: AccountRef) -> Bool {
        switch account {
        case .codex: codexEnabled
        case .codex2: codex2Enabled
        case .claude: claudeEnabled
        case .claude2: claude2Enabled
        case .antigravity: antigravityEnabled
        case .devin: devinEnabled
        }
    }

    public func setEnabled(_ enabled: Bool, for account: AccountRef) {
        switch account {
        case .codex: codexEnabled = enabled
        case .codex2: codex2Enabled = enabled
        case .claude: claudeEnabled = enabled
        case .claude2: claude2Enabled = enabled
        case .antigravity: antigravityEnabled = enabled
        case .devin: devinEnabled = enabled
        }
    }

    /// Accounts that are on, in display order.
    public var enabledAccounts: [AccountRef] { AccountRef.allCases.filter(isEnabled) }
    public var allAccountsOff: Bool { enabledAccounts.isEmpty }

    /// Rename: stores the normalized nickname; an empty result is Reset.
    public func setNickname(_ text: String, for account: AccountRef) {
        guard let nickname = AccountNickname.normalize(text) else {
            resetNickname(for: account)
            return
        }
        guard nicknames[account] != nickname else { return }
        nicknames[account] = nickname
        writeNicknames()
    }

    /// Reset: removes the nickname, and the key once no nickname remains.
    public func resetNickname(for account: AccountRef) {
        guard nicknames.removeValue(forKey: account) != nil else { return }
        writeNicknames()
    }

    private func writeNicknames() {
        let dictionary = Dictionary(uniqueKeysWithValues: nicknames.map { ($0.key.rawValue, $0.value) })
        storage.set(dictionary.isEmpty ? nil : dictionary, forKey: Key.accountNicknames)
    }

    /// Validates each stored entry on its own, so one malformed value keeps the others.
    private static func loadNicknames(_ value: Any?) -> [AccountRef: String] {
        guard let dictionary = value as? [String: Any] else { return [:] }
        var nicknames: [AccountRef: String] = [:]
        for (key, value) in dictionary {
            guard let account = AccountRef(rawValue: key), let nickname = value as? String,
                  AccountNickname.isValidStored(nickname) else { continue }
            nicknames[account] = nickname
        }
        return nicknames
    }

    /// Pushes the effective poll interval and usage cadence, writing only values that changed
    /// so an unchanged value never restarts a timer.
    /// The stores share one history in the app; each distinct one is listed once.
    private var usageHistories: [UsageHistory] {
        var result: [UsageHistory] = []
        for history in [codexStore.history?.usage, claudeStore.history?.usage, claude2Store.history?.usage, antigravityStore.history?.usage, devinStore.history?.usage].compactMap({ $0 })
        where !result.contains(where: { $0 === history }) {
            result.append(history)
        }
        return result
    }

    /// LH1 Settings › Delete History: raw readings and summaries. The 48 h pace cache stays.
    public func deleteUsageHistory() {
        for history in usageHistories { history.deleteAll() }
    }

    private func applyEffectiveCadences(active: Bool? = nil) {
        let effective = LowBatteryEffective.resolve(
            normalPollInterval: pollInterval,
            normalUsageCadence: usageCadence,
            custom: lowBatteryCustom,
            active: active ?? threadStore.lowBatteryActive
        )
        if threadStore.pollInterval != effective.pollInterval {
            threadStore.pollInterval = effective.pollInterval
        }
        if codexStore.cadence != effective.usageCadence {
            codexStore.cadence = effective.usageCadence
        }
        antigravityStore.cadence = effective.usageCadence
        if devinStore.cadence != effective.usageCadence {
            devinStore.cadence = effective.usageCadence
        }
        for store in [claudeStore, claude2Store] where store.cadence != effective.usageCadence {
            store.cadence = effective.usageCadence
        }
    }
}

/// A validated second-account folder: inside the home folder, never the first account's own
/// folder or another tool's folder Vigil must not cause writes to. Existence is checked
/// separately; Vigil never creates it.
public struct AccountFolder: Equatable, Sendable {
    public enum Provider: Sendable { case claude, codex }

    public enum Problem: Error, Equatable, Sendable {
        case empty
        case outsideHome
        case firstAccountFolder
        case firstCodexAccountFolder
        case reserved

        public var message: String {
            switch self {
            case .empty: "Enter a folder"
            case .outsideHome: "Choose a folder inside your home folder"
            case .firstAccountFolder: "That is the first Claude account’s folder"
            case .firstCodexAccountFolder: "That is the first Codex account’s folder"
            case .reserved: "Vigil can’t use that folder"
            }
        }
    }

    /// As shown and stored: `~/…` for a folder inside the home folder.
    public let text: String
    /// Absolute, `~` expanded, no trailing slash, symlinks not resolved.
    public let url: URL

    public static func validate(_ raw: String, provider: Provider, userHome: URL) throws -> AccountFolder {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Problem.empty }
        let home = userHome.standardizedFileURL.path
        let expanded: String
        if trimmed == "~" { expanded = home }
        else if trimmed.hasPrefix("~/") { expanded = home + "/" + trimmed.dropFirst(2) }
        else { expanded = trimmed }
        guard expanded.hasPrefix("/") else { throw Problem.outsideHome }
        let path = URL(fileURLWithPath: expanded).standardizedFileURL.path
        guard path.hasPrefix(home + "/") else { throw Problem.outsideHome }
        let relative = String(path.dropFirst(home.count + 1))
        try check(relative, provider: provider)
        // A symlink inside the home folder can point at a reserved folder; the target is checked too.
        let resolvedHome = userHome.resolvingSymlinksInPath().standardizedFileURL.path
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        if resolved.hasPrefix(resolvedHome + "/") {
            try check(String(resolved.dropFirst(resolvedHome.count + 1)), provider: provider)
        }
        return AccountFolder(text: "~/" + relative, url: URL(fileURLWithPath: path, isDirectory: true))
    }

    private static func check(_ relative: String, provider: Provider) throws {
        // macOS folders are case-insensitive by default, so `~/.T3` is `~/.t3`.
        let first = (relative.split(separator: "/").first.map(String.init) ?? relative).lowercased()
        switch provider {
        case .claude:
            if first == ".claude" { throw Problem.firstAccountFolder }
            if first == ".claude.json" || first == ".t3" || first.hasPrefix(".codex") { throw Problem.reserved }
        case .codex:
            if first == ".codex" { throw Problem.firstCodexAccountFolder }
            if first == ".t3" || first.hasPrefix(".claude") { throw Problem.reserved }
        }
    }
}

/// The Claude 2 spelling of `AccountFolder`, kept so its callers read as before.
public enum Claude2Folder {
    public typealias Problem = AccountFolder.Problem

    public static func validate(_ raw: String, userHome: URL) throws -> AccountFolder {
        try AccountFolder.validate(raw, provider: .claude, userHome: userHome)
    }
}

/// The unified "Refresh usage" and panel-open refresh (D2 amendment 2026-09-25). Each account
/// keeps its own single-flight and probe throttle. A Claude row paused after unexpected
/// activity is skipped and needs an explicit Retry Claude.
@MainActor
public enum UsageRefresh {
    @discardableResult
    public static func userInitiated(codex: CodexUsageStore, claude: [ClaudeUsageStore], antigravity: AntigravityUsageStore? = nil, devin: DevinUsageStore? = nil) -> Bool {
        var started = false
        for account in CodexAccountID.allCases where codex.refresh(account: account) { started = true }
        for store in claude where store.requestRefresh() { started = true }
        if antigravity?.requestRefresh() == true { started = true }
        if devin?.requestRefresh() == true { started = true }
        return started
    }

    /// The status menu row and the panel's ⌘R recheck eligibility at action time.
    @discardableResult
    public static func refreshIfAllowed(codex: CodexUsageStore, claude: [ClaudeUsageStore], antigravity: AntigravityUsageStore? = nil, devin: DevinUsageStore? = nil) -> Bool {
        guard canRefresh(codex: codex, claude: claude, antigravity: antigravity, devin: devin) else { return false }
        return userInitiated(codex: codex, claude: claude, antigravity: antigravity, devin: devin)
    }

    public static func canRefresh(codex: CodexUsageStore, claude: [ClaudeUsageStore], antigravity: AntigravityUsageStore? = nil, devin: DevinUsageStore? = nil) -> Bool {
        codex.canRefreshAny || claude.contains(where: \.canRequestRefresh)
            || antigravity?.canRequestRefresh == true || devin?.canRequestRefresh == true
    }

    public static func isRefreshing(codex: CodexUsageStore, claude: [ClaudeUsageStore], antigravity: AntigravityUsageStore? = nil, devin: DevinUsageStore? = nil) -> Bool {
        codex.isRefreshingAny || claude.contains(where: \.row.isRefreshing)
            || antigravity?.row.isRefreshing == true || devin?.row.isRefreshing == true
    }

    /// "Check Again" when no usage source is shown: rechecks setup and refreshes eligible
    /// accounts. Devin can refresh before its cache exists.
    @discardableResult
    public static func checkAgain(codex: CodexUsageStore, claude: [ClaudeUsageStore], antigravity: AntigravityUsageStore? = nil, devin: DevinUsageStore? = nil) -> Bool {
        antigravity?.checkSetup()
        codex.checkSetup()
        claude.forEach { $0.checkSetup() }
        return userInitiated(codex: codex, claude: claude, antigravity: antigravity, devin: devin)
    }

    /// Why the unified control is disabled; nil when it can refresh something.
    public static func disabledReason(codex: CodexUsageStore, claude: [ClaudeUsageStore], antigravity: AntigravityUsageStore? = nil, devin: DevinUsageStore? = nil) -> String? {
        if canRefresh(codex: codex, claude: claude, antigravity: antigravity, devin: devin) { return nil }
        if isRefreshing(codex: codex, claude: claude, antigravity: antigravity, devin: devin) { return "Refreshing" }
        if allOff(codex: codex, claude: claude, antigravity: antigravity, devin: devin) { return allOffReason }
        var cooldowns = CodexAccountID.allCases.compactMap {
            codex.availability($0).isVisible ? codex.cooldownRemaining($0) : nil
        }
        for store in claude where store.availability.isVisible && !store.isPausedAfterActivity {
            if let remaining = store.cooldownRemaining { cooldowns.append(remaining) }
        }
        if let store = antigravity, store.availability.isVisible, !store.isPausedAfterActivity, let remaining = store.cooldownRemaining { cooldowns.append(remaining) }
        if let remaining = cooldowns.min() { return "Ready in \(Int(remaining.rounded(.up)))s" }
        if antigravity?.isPausedAfterActivity == true { return "Antigravity paused — use Retry Antigravity" }
        if let paused = claude.first(where: \.isPausedAfterActivity) {
            return paused.account == .claude ? "Claude paused — use Retry Claude" : "Claude 2 paused — use Retry Claude 2"
        }
        return "No usage account to refresh"
    }

    public static let allOffReason = "All accounts are off"

    /// Every account's setting is off (CA3).
    public static func allOff(codex: CodexUsageStore, claude: [ClaudeUsageStore], antigravity: AntigravityUsageStore? = nil, devin: DevinUsageStore? = nil) -> Bool {
        codex.enabledAccounts.isEmpty && !claude.contains(where: \.isEnabled) && antigravity?.isEnabled != true && devin?.isEnabled != true
    }

    public static func hasVisibleSource(codex: CodexUsageStore, claude: [ClaudeUsageStore], antigravity: AntigravityUsageStore? = nil, devin: DevinUsageStore? = nil) -> Bool {
        CodexAccountID.allCases.contains { codex.availability($0).isVisible } || claude.contains { $0.availability.isVisible }
            || antigravity?.availability.isVisible == true || devin?.availability.isVisible == true
    }

    // One Claude account (tests and callers that only know the default store).
    @discardableResult
    public static func userInitiated(codex: CodexUsageStore, claude: ClaudeUsageStore) -> Bool { userInitiated(codex: codex, claude: [claude]) }
    public static func canRefresh(codex: CodexUsageStore, claude: ClaudeUsageStore) -> Bool { canRefresh(codex: codex, claude: [claude]) }
    public static func isRefreshing(codex: CodexUsageStore, claude: ClaudeUsageStore) -> Bool { isRefreshing(codex: codex, claude: [claude]) }
    @discardableResult
    public static func checkAgain(codex: CodexUsageStore, claude: ClaudeUsageStore) -> Bool { checkAgain(codex: codex, claude: [claude]) }
    public static func disabledReason(codex: CodexUsageStore, claude: ClaudeUsageStore) -> String? { disabledReason(codex: codex, claude: [claude]) }
    public static func hasVisibleSource(codex: CodexUsageStore, claude: ClaudeUsageStore) -> Bool { hasVisibleSource(codex: codex, claude: [claude]) }
}
