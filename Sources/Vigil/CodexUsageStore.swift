import Combine
import Foundation

@MainActor
public final class CodexUsageStore: ObservableObject {
    public typealias Probe = @Sendable (CodexAccountID) async throws -> CodexUsageSnapshot

    public typealias HomeCheck = @Sendable (CodexAccountID) -> Bool?

    public typealias ResetUse = @Sendable (CodexResetRequest) async -> CodexResetReport

    @Published public private(set) var rows: [CodexUsageRow] = CodexAccountID.allCases.map(CodexUsageRow.init)
    /// Latest read-only home check per account; a missing key means not determined yet.
    @Published public private(set) var homeExists: [CodexAccountID: Bool] = [:]
    /// In-memory banked-reset use per account; at most one is running.
    @Published public private(set) var resetStatus: [CodexAccountID: CodexResetStatus] = [:]

    lazy var cliResets = CLIResetController(store: self)

    private struct Slot {
        var lastAttempt: ContinuousClock.Instant?
        var lastSuccess: ContinuousClock.Instant?
        /// When an automatic pass last skipped this account as not set up.
        var lastSetupSkip: ContinuousClock.Instant?
        var generation: UInt64 = 0
        var task: Task<Void, Never>?
    }

    /// Automatic refresh interval (D2: 5, 10, 15 or 30 min). Changing it never probes immediately.
    public var cadence: TimeInterval = 300

    private let clock: @Sendable () -> ContinuousClock.Instant
    private let wallClock: @Sendable () -> Date
    private let probe: Probe
    private let resetUse: ResetUse
    private let terminationCleanup: @Sendable () -> Void
    let history: QuotaHistory?
    private let lastUsage: LastUsageCache?
    private var didSeedFromCache = false
    private let homeCheck: HomeCheck
    /// Second account (CA3): its chosen home.
    public let codex2Home: CodexHomeFolder
    /// Accounts whose setting is on (CA3); an account that is off is never probed or shown.
    @Published public private(set) var enabledAccounts = Set(CodexAccountID.allCases)
    public var codex2Enabled: Bool { enabledAccounts.contains(.codex2) }
    private var slots = Dictionary(uniqueKeysWithValues: CodexAccountID.allCases.map { ($0, Slot()) })
    /// Identity of the last fresh row cleared by `reset`, so history from another account is replaced.
    private var resetIdentity: [CodexAccountID: String?] = [:]
    private var timer: DispatchSourceTimer?
    private var isRunning = false
    private var isTerminating = false

    public convenience init(
        probeObject: CodexUsageProbe = CodexUsageProbe(), history: QuotaHistory? = nil, lastUsage: LastUsageCache? = nil
    ) {
        let continuousClock = ContinuousClock()
        let userHome = FileManager.default.homeDirectoryForCurrentUser
        let home = probeObject.codex2Home
        self.init(
            clock: { continuousClock.now },
            wallClock: Date.init,
            probe: probeObject.read,
            resetUse: probeObject.useReset,
            terminationCleanup: probeObject.stopForTermination,
            homeCheck: { account in
                // No second folder chosen reads as missing, never as the first account's.
                guard let url = account == .codex2 ? home.url : account.homeURL(userHome: userHome) else { return false }
                return UsageSetupCheck.directoryExists(url)
            },
            history: history,
            lastUsage: lastUsage,
            codex2Home: home
        )
    }

    /// `homeCheck` returns nil when setup cannot be determined; the default never skips a probe.
    public init(
        clock: @escaping @Sendable () -> ContinuousClock.Instant,
        wallClock: @escaping @Sendable () -> Date,
        probe: @escaping Probe,
        resetUse: @escaping ResetUse = { _ in CodexResetReport(outcome: .notSent(.executableUnavailable)) },
        terminationCleanup: @escaping @Sendable () -> Void = {},
        homeCheck: @escaping HomeCheck = { _ in nil },
        history: QuotaHistory? = nil,
        lastUsage: LastUsageCache? = nil,
        codex2Home: CodexHomeFolder = CodexHomeFolder()
    ) {
        self.codex2Home = codex2Home
        self.clock = clock
        self.wallClock = wallClock
        self.probe = probe
        self.resetUse = resetUse
        self.terminationCleanup = terminationCleanup
        self.history = history
        self.lastUsage = lastUsage
        self.homeCheck = homeCheck
    }

    deinit {
        timer?.cancel()
        for slot in slots.values { slot.task?.cancel() }
    }

    public func row(for account: CodexAccountID) -> CodexUsageRow {
        rows.first(where: { $0.account == account }) ?? CodexUsageRow(account: account)
    }

    public func start(scheduleTimer: Bool = true) {
        guard !isRunning, !isTerminating else { return }
        isRunning = true
        seedFromCache()
        refreshDueAccounts()
        if scheduleTimer { startTimer() }
    }

    /// First start only: enabled accounts with no reading show their last saved limits, marked
    /// cached (and so stale), until the first probe replaces them. Spent windows are dropped.
    private func seedFromCache() {
        guard !didSeedFromCache, let lastUsage else { return }
        didSeedFromCache = true
        let now = wallClock()
        for account in CodexAccountID.allCases where isEnabled(account) && row(for: account).snapshot == nil {
            guard let entry = lastUsage.entry(for: account.rawValue)?.live(at: now) else { continue }
            updateRow(account) { row in
                row.snapshot = entry.codexSnapshot
                row.isCached = true
            }
        }
    }

    public func stop() {
        isRunning = false
        timer?.cancel()
        timer = nil
        for account in CodexAccountID.allCases {
            slots[account]?.generation &+= 1
            slots[account]?.task?.cancel()
            slots[account]?.task = nil
            updateRow(account) { $0.isRefreshing = false }
        }
    }

    public func stopForTermination() {
        guard !isTerminating else { return }
        isTerminating = true
        stop()
        terminationCleanup()
    }

    public func handleWake() {
        guard isRunning, !isTerminating else { return }
        refreshDueAccounts()
    }

    /// A user-initiated refresh. Rechecks setup first; a not-set-up account is never probed.
    @discardableResult
    public func refresh(account: CodexAccountID) -> Bool {
        guard isRunning, !isTerminating, let slot = slots[account], slot.task == nil else { return false }
        checkSetup(account)
        guard availability(account).isVisible else { return false }
        if let lastAttempt = slot.lastAttempt, lastAttempt.duration(to: clock()) < .seconds(15) {
            return false
        }
        begin(account)
        return true
    }

    public func refreshAll() {
        for account in CodexAccountID.allCases { _ = refresh(account: account) }
    }

    public var canRefreshAny: Bool { CodexAccountID.allCases.contains(where: canRefresh) }
    public var isRefreshingAny: Bool { rows.contains(where: \.isRefreshing) }

    /// Wall-clock age of one window, so a retained window shows its own age (D4).
    public func age(of window: UsageWindow) -> TimeInterval { window.age(at: wallClock()) }

    /// Eligible for a user-initiated probe: visible, idle and past the 15 s cooldown.
    public func canRefresh(_ account: CodexAccountID) -> Bool {
        guard isRunning, !isTerminating, let slot = slots[account], slot.task == nil else { return false }
        guard availability(account).isVisible else { return false }
        guard let lastAttempt = slot.lastAttempt else { return true }
        return lastAttempt.duration(to: clock()) >= .seconds(15)
    }

    /// Time left on the account's 15 s cooldown; nil when none applies.
    public func cooldownRemaining(_ account: CodexAccountID) -> TimeInterval? {
        guard let lastAttempt = slots[account]?.lastAttempt else { return nil }
        let remaining = 15 - lastAttempt.duration(to: clock()).timeInterval
        return remaining > 0 ? remaining : nil
    }

    public func availability(_ account: CodexAccountID) -> UsageAvailability {
        if !isEnabled(account) { return .notSetUp }
        return UsageAvailability.codex(row(for: account), homeExists: homeExists[account])
    }

    public func isEnabled(_ account: CodexAccountID) -> Bool { enabledAccounts.contains(account) }

    /// An account turned on or off. Off stops and clears its row, so it is never probed or shown;
    /// on lets a running store probe it at once.
    public func setEnabled(_ enabled: Bool, for account: CodexAccountID) {
        guard enabled != isEnabled(account) else { return }
        if enabled { enabledAccounts.insert(account) } else { enabledAccounts.remove(account) }
        reset(account)
    }

    public func setCodex2Enabled(_ enabled: Bool) { setEnabled(enabled, for: .codex2) }

    /// Clears Codex 2's row, cooldown and any probe in flight (folder change).
    public func resetCodex2() { reset(.codex2) }

    /// Clears one account's row, cooldown and any probe in flight (folder change or toggle). A
    /// running store probes it again at once when it is enabled.
    public func reset(_ account: CodexAccountID) {
        slots[account]?.generation &+= 1
        slots[account]?.task?.cancel()
        slots[account] = Slot(generation: slots[account]?.generation ?? 0)
        let cleared = row(for: account)
        if let snapshot = cleared.snapshot, !cleared.isCached {
            resetIdentity[account] = .some(CodexUsageRow.identity(of: snapshot))
        }
        updateRow(account) { $0 = CodexUsageRow(account: account) }
        lastUsage?.remove(account.rawValue)
        homeExists[account] = nil
        resetStatus[account] = nil
        if isEnabled(account), isRunning, !isTerminating { refreshDueAccounts() }
    }

    /// Re-reads home metadata for every account without probing.
    public func checkSetup() {
        for account in CodexAccountID.allCases { checkSetup(account) }
    }

    private func checkSetup(_ account: CodexAccountID) {
        let exists = homeCheck(account)
        if homeExists[account] != exists { homeExists[account] = exists }
    }

    public func isStale(_ account: CodexAccountID) -> Bool {
        let row = row(for: account)
        if row.isCached { return true }
        guard let success = slots[account]?.lastSuccess else { return row.failure != nil }
        let elapsed = success.duration(to: clock())
        return row.isStale(elapsedSinceSuccess: elapsed >= .zero ? elapsed.timeInterval : 0, cadence: cadence)
    }

    /// Whole-account staleness for display; a retained window shows its own age instead.
    public func isAccountStale(_ account: CodexAccountID) -> Bool {
        let row = row(for: account)
        if row.isCached { return true }
        guard let success = slots[account]?.lastSuccess else { return row.failure != nil }
        let elapsed = success.duration(to: clock())
        return row.isAccountStale(elapsedSinceSuccess: elapsed >= .zero ? elapsed.timeInterval : 0, cadence: cadence)
    }

    public func age(_ account: CodexAccountID) -> TimeInterval? {
        let row = row(for: account)
        if row.isCached, let receivedAt = row.snapshot?.receivedAt { return max(0, wallClock().timeIntervalSince(receivedAt)) }
        guard let success = slots[account]?.lastSuccess else { return nil }
        let elapsed = success.duration(to: clock())
        return max(0, elapsed.timeInterval)
    }

    /// "Use Reset…": any positive reported count, whatever the usage or data age, since the
    /// operation's own preflight read rechecks the account and credit before anything is sent.
    public func resetAvailability(_ account: CodexAccountID) -> CodexResetAvailability {
        let row = row(for: account)
        guard !row.previousAccount, let snapshot = row.snapshot, let resets = snapshot.bankedResets, resets.count > 0 else {
            return .hidden
        }
        if row.isCached { return .disabled("Waiting for a fresh read") }
        if isTerminating { return .disabled("Vigil is quitting") }
        if !isRunning { return .disabled("Usage updates are paused") }
        if resetStatus.values.contains(.running) { return .disabled("A reset is already in progress") }
        if slots[account]?.task != nil { return .disabled("Refreshing; try again in a moment") }
        if homeExists[account] == false { return .disabled(CodexUsageError.accountHomeMissing.displayMessage) }
        guard let identity = CodexUsageRow.identity(of: snapshot) else { return .disabled("Account identity not reported") }
        let target = resets.nextToUse
        return .available(CodexResetRequest(account: account, expectedIdentity: identity, creditID: target?.id, expiry: target?.expiry))
    }

    /// CLI-only wait; the panel keeps its synchronous busy state.
    var waitForRefreshPoll: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) }

    func waitForRefresh(_ account: CodexAccountID) async throws -> Bool {
        let deadline = clock().advanced(by: .seconds(60))
        while slots[account]?.task != nil, !resetStatus.values.contains(.running) {
            if clock() >= deadline { return false }
            try await waitForRefreshPoll()
        }
        return true
    }

    /// Why the account's on/off switch is locked: turning it off mid-use would cancel the reset.
    public func accountSwitchLock(_ account: CodexAccountID) -> String? {
        resetStatus[account] == .running ? "A banked reset is running" : nil
    }

    /// Starts one confirmed use. Rechecks eligibility; a target that changed while confirming is not sent.
    @discardableResult
    public func useReset(_ request: CodexResetRequest) -> Bool {
        let account = request.account
        checkSetup(account)
        switch resetAvailability(account) {
        case .available(let current) where current == request:
            break
        case .disabled where slots[account]?.task != nil || resetStatus.values.contains(.running):
            rejectUse(account, .notSent(.busy))
            return false
        case .disabled:
            return false
        case .available, .hidden:
            rejectUse(account, .targetChanged)
            return false
        }
        slots[account]?.lastAttempt = clock()
        slots[account]?.generation &+= 1
        let generation = slots[account]?.generation ?? 0
        updateRow(account) { $0.isRefreshing = true }
        resetStatus[account] = .running
        let resetUse = self.resetUse
        slots[account]?.task = Task { [weak self] in
            let report = await resetUse(request)
            self?.finishReset(account, generation: generation, report: report)
        }
        return true
    }

    /// Nothing was sent, so a running use or an earlier unknown result stays visible.
    private func rejectUse(_ account: CodexAccountID, _ outcome: CodexResetOutcome) {
        guard resetStatus[account] != .running, resetStatus[account]?.report?.isUnknown != true else { return }
        resetStatus[account] = .finished(CodexResetReport(outcome: outcome))
    }

    /// Panel close: finished results clear, except an unknown result, which stays until the next use.
    public func clearResetResults() {
        for (account, status) in resetStatus where status != .running && status.report?.isUnknown != true {
            resetStatus[account] = nil
        }
    }

    public var reportsSameAccount: Bool {
        let identities = rows.compactMap { $0.snapshot.flatMap(CodexUsageRow.identity) }
        return identities.count == 2 && identities[0] == identities[1]
    }

    #if DEBUG
    /// Preview-only: installs a canned row synchronously and marks the store running without a
    /// timer or probe, so a canvas snapshot never races an in-flight fixture read.
    func seedForPreview(
        _ account: CodexAccountID, snapshot: CodexUsageSnapshot?, failure: CodexUsageError? = nil,
        age: TimeInterval = 0, isRefreshing: Bool = false
    ) {
        isRunning = true
        let now = clock()
        updateRow(account) { row in
            if let snapshot { row.apply(snapshot) }
            if let failure { row.apply(error: failure) }
            row.isRefreshing = isRefreshing
        }
        if snapshot != nil { slots[account]?.lastSuccess = now.advanced(by: .seconds(-age)) }
        slots[account]?.lastAttempt = now.advanced(by: .seconds(-max(age, 60)))
        checkSetup(account)
    }
    #endif

    private func startTimer() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.refreshDueAccounts() }
        timer.resume()
        self.timer = timer
    }

    private func refreshDueAccounts() {
        guard isRunning, !isTerminating else { return }
        let now = clock()
        for account in CodexAccountID.allCases {
            guard let slot = slots[account], slot.task == nil else { continue }
            if let lastAttempt = slot.lastAttempt, lastAttempt.duration(to: now) < .seconds(cadence) { continue }
            if let skipped = slot.lastSetupSkip, skipped.duration(to: now) < .seconds(cadence) { continue }
            checkSetup(account)
            guard availability(account).isVisible else {
                slots[account]?.lastSetupSkip = now
                continue
            }
            begin(account)
        }
    }

    private func begin(_ account: CodexAccountID) {
        guard isRunning, !isTerminating else { return }
        let attempt = clock()
        slots[account]?.lastAttempt = attempt
        slots[account]?.generation &+= 1
        let generation = slots[account]?.generation ?? 0
        updateRow(account) { $0.isRefreshing = true }
        let probe = self.probe
        slots[account]?.task = Task { [weak self] in
            let result: Result<CodexUsageSnapshot, CodexUsageError>
            do {
                result = .success(try await probe(account))
            } catch let error as CodexUsageError {
                result = .failure(error)
            } catch is CancellationError {
                result = .failure(.cancelled)
            } catch {
                result = .failure(.protocolFailure)
            }
            guard let self else { return }
            self.finish(account, generation: generation, result: result)
        }
    }

    private func finish(
        _ account: CodexAccountID,
        generation: UInt64,
        result: Result<CodexUsageSnapshot, CodexUsageError>
    ) {
        guard isRunning, !isTerminating, slots[account]?.generation == generation else { return }
        slots[account]?.task = nil
        switch result {
        case .success(let snapshot): apply(snapshot, to: account)
        case .failure(let error):
            updateRow(account) { $0.apply(error: error) }
            if error == .unsupportedAccount { lastUsage?.remove(account.rawValue) }
        }
    }

    /// The outcome is always kept; readings apply only while this operation still owns the slot.
    private func finishReset(_ account: CodexAccountID, generation: UInt64, report: CodexResetReport) {
        guard !isTerminating else { return }
        resetStatus[account] = .finished(report)
        guard isRunning, slots[account]?.generation == generation else { return }
        slots[account]?.task = nil
        if let reading = report.reading { apply(reading, to: account) }
        if case .notSent(let error) = report.outcome { updateRow(account) { $0.apply(error: error) } }
        if let failure = report.refreshFailure { updateRow(account) { $0.apply(error: failure) } }
        updateRow(account) { $0.isRefreshing = false }
    }

    private func apply(_ snapshot: CodexUsageSnapshot, to account: CodexAccountID) {
        // Cached values carry no identity, so they say nothing about an account change.
        let previous = row(for: account)
        let hadSnapshot = previous.snapshot != nil && !previous.isCached
        let oldIdentity = previous.isCached ? nil : previous.snapshot.flatMap(CodexUsageRow.identity)
        updateRow(account) { $0.apply(snapshot) }
        let current = row(for: account)
        let newIdentity = CodexUsageRow.identity(of: snapshot)
        if !current.previousAccount {
            let replacing = hadSnapshot ? oldIdentity != newIdentity : resetIdentity[account].map { $0 != newIdentity } ?? false
            history?.record(snapshot, slot: account, replacingIdentity: replacing)
            lastUsage?.save(current.snapshot.flatMap(LastUsageCache.Entry.init), for: account.rawValue)
            resetIdentity[account] = nil
        }
        if !current.previousAccount {
            slots[account]?.lastSuccess = clock()
        }
    }

    private func updateRow(_ account: CodexAccountID, _ update: (inout CodexUsageRow) -> Void) {
        guard let index = rows.firstIndex(where: { $0.account == account }) else { return }
        update(&rows[index])
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
