import Combine
import Foundation

/// Reads the stores' current published values into a sanitized `MenuBarInput` (1.0d). Emails,
/// organizations, provider account ids and raw responses never leave this adapter.
@MainActor
public enum MenuBarInputAdapter {
    public static func input(
        threads: ThreadStore, codex: CodexUsageStore, claude: ClaudeUsageStore, settings: SettingsStore, now: Date
    ) -> MenuBarInput {
        MenuBarInput(
            aggregate: threads.aggregateState,
            counts: AttentionCounts(threads.threads),
            health: health(threads.health, problem: threads.readProblem),
            awake: threads.powerAssertion.failure.map { .failed($0.displayLine) }
                ?? (threads.keepAwakeDecision.hold ? .keeping : .notKeeping),
            codex: account(.codex, codex, nickname: settings.nicknames[.codex]),
            codex2: account(.codex2, codex, nickname: settings.nicknames[.codex2]),
            claude: account(claude, nickname: settings.nicknames[.claude]),
            claude2: account(settings.claude2Store, nickname: settings.nicknames[.claude2]),
            antigravity: account(settings.antigravityStore, nickname: settings.nicknames[.antigravity]),
            devin: account(settings.devinStore, nickname: settings.nicknames[.devin], now: now),
            preferences: settings.menuBarPreferences,
            now: now
        )
    }

    static func health(_ health: ReadHealth, problem: T3ReadProblem?) -> MenuBarThreadHealth {
        switch health {
        case .ok: .healthy
        case .stale(let lastGood, _): .lost(lastGood: lastGood)
        case .unavailable:
            switch problem {
            case nil: .starting
            case .notFound?: .notFound
            case .unreadable?: .lost(lastGood: nil)
            }
        }
    }

    static func account(_ id: CodexAccountID, _ store: CodexUsageStore, nickname: String?) -> MenuBarAccountInput {
        let row = store.row(for: id)
        let snapshot = row.snapshot
        var windows: [MenuBarWindowInput] = []
        if let window = snapshot?.fiveHour { windows.append(MenuBarWindowInput(kind: .fiveHour, window: window)) }
        if let window = snapshot?.weekly { windows.append(MenuBarWindowInput(kind: .weekly, window: window)) }
        return MenuBarAccountInput(
            account: AccountRef(id), nickname: nickname, availability: store.availability(id),
            failure: row.failure?.displayMessage, previousAccount: row.previousAccount,
            accountStale: store.isAccountStale(id), age: store.age(id), receivedAt: snapshot?.receivedAt,
            isRefreshing: row.isRefreshing, source: source("Codex app-server", version: snapshot?.codexVersion),
            windows: windows, bankedResets: snapshot?.bankedResets
        )
    }

    static func account(_ store: ClaudeUsageStore, nickname: String?) -> MenuBarAccountInput {
        let row = store.row
        let snapshot = row.snapshot
        var windows: [MenuBarWindowInput] = []
        if let window = snapshot?.fiveHour { windows.append(MenuBarWindowInput(kind: .fiveHour, window: window)) }
        if let window = snapshot?.weekly { windows.append(MenuBarWindowInput(kind: .weekly, window: window)) }
        for model in snapshot?.models ?? [] {
            windows.append(MenuBarWindowInput(kind: .model(model.id), name: model.displayName, window: model.window))
        }
        return MenuBarAccountInput(
            account: AccountRef(store.account), nickname: nickname, availability: store.availability,
            failure: row.failure?.displayMessage, isPaused: store.isPausedAfterActivity,
            previousAccount: row.previousAccount, accountStale: store.isAccountStale, age: store.age,
            receivedAt: snapshot?.receivedAt, isRefreshing: row.isRefreshing,
            source: source("Claude Code usage (experimental)", version: snapshot?.claudeVersion),
            windows: windows
        )
    }

    static func account(_ store: AntigravityUsageStore, nickname: String?) -> MenuBarAccountInput {
        MenuBarAccountInput(account: .antigravity, nickname: nickname, availability: store.availability,
                            failure: store.row.failure?.displayMessage, isPaused: store.isPausedAfterActivity,
                            accountStale: store.isAccountStale, age: store.age, receivedAt: store.row.snapshot?.receivedAt,
                            isRefreshing: store.row.isRefreshing,
                            windows: store.visibleBuckets.compactMap { bucket in
                                bucket.window.map { MenuBarWindowInput(kind: bucket.kind, name: bucket.label, window: $0) }
                            })
    }

    static func account(_ store: DevinUsageStore, nickname: String?, now: Date) -> MenuBarAccountInput {
        let spentReason = store.row.reading?.weekly?.resetsAt == nil ? "reading expired after 7 days" : "weekly reset since last reading"
        return MenuBarAccountInput(account: .devin, nickname: nickname, availability: store.availability,
                            failure: store.row.failure?.displayMessage, accountStale: store.isAccountStale(at: now),
                            age: store.age(at: now), receivedAt: store.row.reading?.fetchedAt,
                            isRefreshing: store.row.isRefreshing,
                            windows: store.liveWindow(at: now).map { [MenuBarWindowInput(kind: .weekly, window: $0)] } ?? [],
                            missingWindowReason: store.isSpent(at: now) ? spentReason : nil,
                            noReading: store.row.noReading)
    }

    /// A fixed source label plus a version reduced to version characters.
    static func source(_ label: String, version: String?) -> String {
        let allowed = Set("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-+")
        let clean = String((version ?? "").filter(allowed.contains).prefix(24))
        return clean.isEmpty ? label : "\(label), version \(clean)"
    }
}

/// Keeps the status item's presentation current (1.0d). Every relevant published input is
/// coalesced into one main-queue update, so a row/health/aggregate transaction yields one
/// coherent input read after `@Published` has assigned. A 30 s presentation-only tick re-resolves
/// ages and conditions while the panel is closed; it never reads files, launches probes or
/// refreshes anything.
@MainActor
public final class MenuBarPresenter {
    public static let tickInterval: TimeInterval = 30

    public private(set) var presentation: MenuBarPresentation
    /// Called only when the resolved presentation actually changes.
    public var onChange: ((MenuBarPresentation) -> Void)?

    private let threads: ThreadStore
    private let codex: CodexUsageStore
    private let claude: ClaudeUsageStore
    private let settings: SettingsStore
    private let now: () -> Date
    private let scheduleTick: Bool
    private var subscriptions = Set<AnyCancellable>()
    private var tickTimer: Timer?
    private var updateQueued = false
    private var isActive = false

    public init(
        threads: ThreadStore, codex: CodexUsageStore, claude: ClaudeUsageStore, settings: SettingsStore,
        now: @escaping () -> Date = Date.init, scheduleTick: Bool = true
    ) {
        self.threads = threads
        self.codex = codex
        self.claude = claude
        self.settings = settings
        self.now = now
        self.scheduleTick = scheduleTick
        presentation = MenuBarReadoutFormatter.resolve(
            MenuBarInputAdapter.input(threads: threads, codex: codex, claude: claude, settings: settings, now: now())
        )
    }

    public var isTicking: Bool { tickTimer != nil }

    public func start() {
        guard !isActive else { return }
        isActive = true
        let changes: [AnyPublisher<Void, Never>] = [
            threads.$threads.map { _ in () }.eraseToAnyPublisher(),
            threads.$aggregateState.map { _ in () }.eraseToAnyPublisher(),
            threads.$health.map { _ in () }.eraseToAnyPublisher(),
            threads.$keepAwakeDecision.map { _ in () }.eraseToAnyPublisher(),
            threads.$hold.map { _ in () }.eraseToAnyPublisher(),
            codex.$rows.map { _ in () }.eraseToAnyPublisher(),
            codex.$homeExists.map { _ in () }.eraseToAnyPublisher(),
            codex.$enabledAccounts.map { _ in () }.eraseToAnyPublisher(),
            claude.$row.map { _ in () }.eraseToAnyPublisher(),
            claude.$isEnabled.map { _ in () }.eraseToAnyPublisher(),
            claude.$setup.map { _ in () }.eraseToAnyPublisher(),
            claude.$isPausedAfterActivity.map { _ in () }.eraseToAnyPublisher(),
            settings.claude2Store.$row.map { _ in () }.eraseToAnyPublisher(),
            settings.claude2Store.$setup.map { _ in () }.eraseToAnyPublisher(),
            settings.claude2Store.$isPausedAfterActivity.map { _ in () }.eraseToAnyPublisher(),
            settings.claude2Store.$isEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarCodexMarker.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarAccountBadges.map { _ in () }.eraseToAnyPublisher(),
            settings.antigravityStore.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            settings.$antigravityEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$antigravityShowGeminiBuckets.map { _ in () }.eraseToAnyPublisher(),
            settings.$antigravityShowArgonBuckets.map { _ in () }.eraseToAnyPublisher(),
            settings.$antigravityShowOtherBuckets.map { _ in () }.eraseToAnyPublisher(),
            settings.$antigravityShowSharedBuckets.map { _ in () }.eraseToAnyPublisher(),
            settings.devinStore.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            settings.$devinEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarMode.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarLimits.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarHideFullLimits.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarShowUsage.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarWindowNames.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarLabels.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarWaitingCount.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarFiveHourMarker.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarWeeklyMarker.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarMarkerScope.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarMarkerPosition.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarHighestAlso.map { _ in () }.eraseToAnyPublisher(),
            settings.$nicknames.map { _ in () }.eraseToAnyPublisher(),
            // Cadence changes move the staleness boundary.
            settings.$usageCadence.map { _ in () }.eraseToAnyPublisher(),
            settings.$lowBatteryUsageCadence.map { _ in () }.eraseToAnyPublisher(),
            threads.$lowBatteryActive.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .sink { [weak self] in self?.requestUpdate() }
            .store(in: &subscriptions)
        if scheduleTick {
            let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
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

    /// The presentation tick: re-resolves from current store values only.
    public func tick() { update() }

    /// Queues one update after the current transaction, when every `@Published` value is set.
    public func requestUpdate() {
        guard !updateQueued else { return }
        updateQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateQueued = false
                // An update queued before stop() must not run after it.
                if self.isActive { self.update() }
            }
        }
    }

    /// Resolves now; used on wake and after appearance or screen changes.
    public func update() {
        let next = MenuBarReadoutFormatter.resolve(
            MenuBarInputAdapter.input(threads: threads, codex: codex, claude: claude, settings: settings, now: now())
        )
        guard next != presentation else { return }
        presentation = next
        onChange?(next)
    }
}
