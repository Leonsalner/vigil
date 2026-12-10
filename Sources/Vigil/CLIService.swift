import Foundation
import os
import VigilCLICore

private let cliLog = Logger(subsystem: "com.leon.vigil", category: "cli")

/// Answers the `vigil` CLI from the in-memory stores. Reads never start a probe; `refresh`
/// uses each store's own refresh and 15 s cooldown.
@MainActor
public final class CLIService {
    private let threads: ThreadStore?
    private let codex: CodexUsageStore
    private let claude: [ClaudeUsageStore]
    private let antigravity: AntigravityUsageStore?
    private let devin: DevinUsageStore?
    private let accountFolders: () -> [String: URL]
    private let t3SettingsURL: URL
    private let userHome: URL
    private let now: () -> Date
    private let calendar: Calendar
    private var server: CLISocketServer?

    public init(
        threads: ThreadStore?, codex: CodexUsageStore, claude: [ClaudeUsageStore], antigravity: AntigravityUsageStore? = nil,
        devin: DevinUsageStore? = nil, accountFolders: @escaping () -> [String: URL],
        t3SettingsURL: URL = T3Instances.defaultSettingsURL,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: @escaping () -> Date = Date.init,
        calendar: Calendar = .current
    ) {
        self.threads = threads
        self.codex = codex
        self.claude = claude
        self.antigravity = antigravity
        self.devin = devin
        self.accountFolders = accountFolders
        self.t3SettingsURL = t3SettingsURL
        self.userHome = userHome
        self.now = now
        self.calendar = calendar
    }

    /// Starts listening; a failure (for example, a second Vigil) only logs.
    public func start(socketURL: URL = CLISocket.defaultURL) {
        let server = CLISocketServer(socketURL: socketURL) { [weak self] request in
            await self?.respond(request) ?? CLIResponse(error: "Vigil is quitting")
        }
        do {
            try server.start()
            self.server = server
        } catch {
            cliLog.error("CLI socket not started: \(String(describing: error), privacy: .public)")
        }
    }

    public func stop() {
        codex.cliResets.declinePrompts()
        server?.stop()
        server = nil
    }

    public func respond(_ request: CLIRequest) async -> CLIResponse {
        // Agent state comes from a fresh T3 read, not the last poll (up to 30 s old).
        if let threads, request.command == .status
            || (request.command == .sleep && [.now, .whenDone].contains(request.sleep) && threads.agentSleepEnabled) {
            await threads.refreshThreads()
        }
        guard request.command == .reset else { return handle(request) }
        guard let name = request.account else { return CLIResponse(error: "Name one Codex account") }
        if ["claude", "claude1", "claude2"].contains(name) { return CLIResponse(error: "Claude has no banked resets") }
        if CLIAccounts.canonical(name) == "antigravity" { return CLIResponse(error: "Antigravity has no banked resets") }
        if name == "devin" { return CLIResponse(error: "Devin has no banked resets") }
        guard let account = CodexAccountID(rawValue: name == "codex1" ? "codex" : name) else {
            return CLIResponse(error: "Name one Codex account")
        }
        return CLIResponse(reset: await codex.cliResets.request(account, force: request.force == true))
    }

    public func handle(_ request: CLIRequest) -> CLIResponse {
        switch request.command {
        case .reset: return CLIResponse(error: "Reset needs the asynchronous handler")
        case .limits: return CLIResponse(limits: limits())
        case .status: return status().map { CLIResponse(status: $0) } ?? CLIResponse(error: "Agent status unavailable")
        case .refresh:
            if let account = request.account, !CLIAccounts.all.contains(account) {
                return CLIResponse(error: "Unknown account \(account)")
            }
            return CLIResponse(refresh: refresh(account: request.account))
        case .sleep:
            return sleep(request)
        case .hold:
            return hold(request)
        }
    }

    // MARK: - limits

    public func limits() -> LimitsReport {
        let date = now()
        let instances = T3Instances.map(settingsURL: t3SettingsURL, accountFolders: accountFolders(), userHome: userHome)
        var accounts: [AccountLimits] = CodexAccountID.allCases.map { codexLimits($0, now: date) }
        accounts += claude.map { claudeLimits($0, now: date) }
        accounts.append(antigravity.map { antigravityLimits($0, now: date) } ?? AccountLimits(id: "antigravity", status: .disabled))
        accounts.append(devin.map { devinLimits($0, now: date) } ?? AccountLimits(id: "devin", status: .disabled))
        for index in accounts.indices { accounts[index].t3Instances = instances?[accounts[index].id] }
        return LimitsReport(vigilRunning: true, generatedAt: date, accounts: accounts)
    }

    private func codexLimits(_ account: CodexAccountID, now: Date) -> AccountLimits {
        let id = account.rawValue
        guard codex.isEnabled(account) else { return AccountLimits(id: id, status: .disabled) }
        let row = codex.row(for: account)
        let error = row.previousAccount ? "Different account signed in; confirming" : row.failure?.displayMessage
        guard let snapshot = row.snapshot else {
            if let error { return AccountLimits(id: id, status: .failed, refreshing: row.isRefreshing, error: error) }
            if codex.availability(account) == .notSetUp {
                return AccountLimits(id: id, status: .failed, error: CodexUsageError.accountHomeMissing.displayMessage)
            }
            return AccountLimits(id: id, status: .unknown, refreshing: row.isRefreshing)
        }
        let windows = [("fiveHour", snapshot.fiveHour), ("weekly", snapshot.weekly)].compactMap { kind, window in
            window.map {
                Self.window(kind, $0, fresh: !codex.isAccountStale(account) &&
                    $0.observedAt >= snapshot.receivedAt,
                    now: now, provider: "codex", slot: id, history: codex.history)
            }
        }
        return AccountLimits(
            id: id, status: codex.isStale(account) ? .cached : .fresh, refreshing: row.isRefreshing,
            lastSuccess: row.isCached ? snapshot.receivedAt : row.lastSuccess,
            ageSeconds: codex.age(account).map { Int($0) }, error: error,
            windows: windows.filter { !$0.isSpent(at: now) },
            bankedResets: row.previousAccount ? nil : snapshot.bankedResets.map {
                BankedResetLimits(count: $0.count, soonestExpiry: $0.soonestExpiry)
            }
        )
    }

    private func claudeLimits(_ store: ClaudeUsageStore, now: Date) -> AccountLimits {
        let id = store.account.rawValue
        guard store.isEnabled else { return AccountLimits(id: id, status: .disabled) }
        let row = store.row
        var error = row.previousAccount ? "Different account signed in; confirming" : row.failure?.displayMessage
        if store.isPausedAfterActivity, error == nil { error = ClaudeUsageError.unexpectedActivity.displayMessage }
        guard let snapshot = row.snapshot else {
            if let error { return AccountLimits(id: id, status: .failed, refreshing: row.isRefreshing, error: error) }
            if store.availability == .notSetUp { return AccountLimits(id: id, status: .failed, error: "Not set up") }
            return AccountLimits(id: id, status: .unknown, refreshing: row.isRefreshing)
        }
        var windows = [("fiveHour", snapshot.fiveHour), ("weekly", snapshot.weekly)].compactMap { kind, window in
            window.map {
                Self.window(kind, $0, fresh: !store.isAccountStale &&
                    $0.observedAt >= snapshot.receivedAt,
                    now: now, provider: "claude", slot: id, history: store.history)
            }
        }
        windows += snapshot.models.map {
            Self.window("model", $0.window, model: $0.id, fresh: !store.isAccountStale &&
                $0.window.observedAt >= snapshot.receivedAt,
                now: now, provider: "claude", slot: id, history: store.history)
        }
        return AccountLimits(
            id: id, status: store.isStale ? .cached : .fresh, refreshing: row.isRefreshing,
            lastSuccess: row.isCached ? snapshot.receivedAt : row.lastSuccess,
            ageSeconds: store.age.map { Int($0) }, error: error,
            windows: windows.filter { !$0.isSpent(at: now) }
        )
    }

    private func antigravityLimits(_ store: AntigravityUsageStore, now: Date) -> AccountLimits {
        guard store.isEnabled else { return .init(id: "antigravity", status: .disabled) }
        let row = store.row
        guard let snapshot = row.snapshot else {
            if store.availability == .notSetUp {
                return .init(id: "antigravity", status: .failed, refreshing: row.isRefreshing, error: "Not set up")
            }
            return .init(id: "antigravity", status: row.failure == nil ? .unknown : .failed,
                         refreshing: row.isRefreshing, error: row.failure?.displayMessage)
        }
        let windows = store.visibleBuckets.compactMap { bucket -> WindowLimits? in
            guard let window = bucket.window else { return nil }
            let fresh = !store.isAccountStale && bucket.observedAt >= snapshot.receivedAt
            return WindowLimits(kind: "bucket", usedPercent: window.usedPercent, windowMinutes: window.durationMinutes,
                                resetsAt: window.resetsAt, observedAt: window.observedAt,
                                pace: Self.pace(window, fresh: fresh, now: now, evidence: store.history?.evidence(for: bucket.key, window: window) ?? .init()),
                                learnedForecast: fresh ? store.history?.forecaster?.forecast(for: bucket.key, window: window)?.info : nil,
                                bucketID: bucket.id, displayName: bucket.label, group: bucket.group, rawWindow: bucket.rawWindow)
        }.filter { !$0.isSpent(at: now) }
        let unavailable = store.visibleBuckets.compactMap { bucket -> UnavailableBucket? in
            guard let reason = bucket.unavailableReason else { return nil }
            return .init(bucketID: bucket.id, displayName: bucket.label, group: bucket.group, rawWindow: bucket.rawWindow,
                         usedPercent: bucket.usedPercent, resetsAt: bucket.resetsAt, observedAt: bucket.observedAt, reason: reason)
        }
        return .init(id: "antigravity", status: store.isStale ? .cached : .fresh, refreshing: row.isRefreshing,
                     lastSuccess: snapshot.receivedAt, ageSeconds: store.age.map(Int.init), error: row.failure?.displayMessage,
                     windows: windows, unavailableBuckets: unavailable.isEmpty ? nil : unavailable)
    }

    private func devinLimits(_ store: DevinUsageStore, now: Date) -> AccountLimits {
        guard store.isEnabled else { return .init(id: "devin", status: .disabled) }
        let row = store.row
        guard let reading = row.reading else {
            if let failure = row.failure { return .init(id: "devin", status: .failed, refreshing: row.isRefreshing, error: failure.displayMessage) }
            if store.availability == .notSetUp { return .init(id: "devin", status: .failed, refreshing: row.isRefreshing, error: "Not set up") }
            return .init(id: "devin", status: .unknown, refreshing: row.isRefreshing, error: row.noReading ? "No Devin usage yet" : nil)
        }
        let stale = store.isAccountStale(at: now), spent = store.isSpent(at: now)
        let windows = store.liveWindow(at: now).map {
            [Self.window("weekly", $0, fresh: !stale, now: now, provider: "devin", slot: "devin", history: store.history)]
        } ?? []
        let error = row.failure?.displayMessage
            ?? (spent ? (reading.weekly?.resetsAt == nil ? DevinUsageStore.expiredMessage : DevinUsageStore.spentMessage)
                : reading.weeklyReported ? nil : DevinUsageError.weeklyNotReported.displayMessage)
        return .init(id: "devin", status: stale || spent ? .cached : .fresh, refreshing: row.isRefreshing,
                     lastSuccess: reading.fetchedAt, ageSeconds: store.age(at: now).map(Int.init), error: error, windows: windows)
    }

    private static func window(_ kind: String, _ window: UsageWindow, model: String? = nil,
                               fresh: Bool, now: Date, provider: String, slot: String,
                               history: QuotaHistory?) -> WindowLimits {
        let key = QuotaKey(provider: provider, slot: slot, durationMinutes: window.durationMinutes, modelID: model)
        return WindowLimits(kind: kind, model: model, usedPercent: window.usedPercent, windowMinutes: window.durationMinutes,
                            resetsAt: window.resetsAt, observedAt: window.observedAt,
                            pace: pace(window, fresh: fresh, now: now, evidence: history?.evidence(for: key, window: window) ?? .init()),
                            learnedForecast: fresh ? history?.forecaster?.forecast(for: key, window: window)?.info : nil)
    }

    nonisolated static func pace(_ window: UsageWindow, fresh: Bool, now: Date,
                                 evidence: QuotaPace.Evidence = .init()) -> WindowPace {
        let pace = QuotaPace(window: window, fresh: fresh, now: now, evidence: evidence)
        let position: WindowPace.Position
        switch pace.position {
        case .below: position = .below
        case .on: position = .on
        case .above: position = .above
        case .unknown: position = .unknown
        }
        return WindowPace(position: position, elapsedPercent: pace.elapsedPercent,
                          average: projection(pace.average, label: "window average", resetsAt: window.resetsAt),
                          recent: projection(pace.recent, label: "recent measured", resetsAt: window.resetsAt))
    }

    nonisolated static func projection(_ projection: QuotaPace.Projection, label: String,
                                       resetsAt: Date?) -> WindowPace.Projection {
        switch projection {
        case .runsOut(let lead):
            return .init(label: label, state: .runsOut, runsOutAt: resetsAt?.addingTimeInterval(-lead))
        case .aroundReset: return .init(label: label, state: .aroundReset)
        case .lasts(let remaining): return .init(label: label, state: .lasts, remainingPercent: remaining)
        case .limitReached: return .init(label: label, state: .limitReached)
        case .resetDue: return .init(label: label, state: .resetDue)
        case .unavailable: return .init(label: label, state: .unavailable)
        case .tooEarly: return .init(label: label, state: .tooEarly)
        case .collecting: return .init(label: label, state: .collecting)
        case .tooLittle: return .init(label: label, state: .tooLittle)
        case .invalidated(let reason): return .init(label: label, state: .invalidated, reason: reason.text)
        }
    }

    // MARK: - refresh

    public func refresh(account: String?) -> RefreshReport {
        var started: [String] = [], skipped: [RefreshReport.Skip] = []
        for id in CLIAccounts.all where account == nil || account == id {
            if let codexAccount = CodexAccountID(rawValue: id) {
                if codex.refresh(account: codexAccount) { started.append(id) } else { skipped.append(codexSkip(codexAccount)) }
            } else if id == "antigravity" {
                if let store = antigravity, store.requestRefresh() { started.append(id) }
                else {
                    let reason: String
                    if antigravity?.isEnabled != true { reason = "disabled" }
                    else if antigravity?.isPausedAfterActivity == true { reason = "paused" }
                    else if antigravity?.row.isRefreshing == true { reason = "refreshing" }
                    else if antigravity?.availability == .notSetUp { reason = "not set up" }
                    else if antigravity?.cooldownRemaining != nil { reason = "cooldown" }
                    else { reason = "unavailable" }
                    let seconds = reason == "cooldown" ? antigravity?.cooldownRemaining.map { Int($0.rounded(.up)) } : nil
                    skipped.append(.init(account: id, reason: reason, secondsLeft: seconds))
                }
            } else if id == "devin" {
                guard let store = devin, store.isEnabled else { skipped.append(.init(account: id, reason: "disabled")); continue }
                if store.requestRefresh() { started.append(id) }
                else { skipped.append(.init(account: id, reason: store.row.isRefreshing ? "refreshing" : "unavailable")) }
            } else if let store = claude.first(where: { $0.account.rawValue == id }) {
                if store.requestRefresh() { started.append(id) } else { skipped.append(claudeSkip(store)) }
            }
        }
        return RefreshReport(started: started, skipped: skipped)
    }

    private func codexSkip(_ account: CodexAccountID) -> RefreshReport.Skip {
        let id = account.rawValue
        if !codex.isEnabled(account) { return .init(account: id, reason: "disabled") }
        if codex.row(for: account).isRefreshing { return .init(account: id, reason: "refreshing") }
        if !codex.availability(account).isVisible { return .init(account: id, reason: "not set up") }
        if let left = codex.cooldownRemaining(account) { return .init(account: id, reason: "cooldown", secondsLeft: Int(left.rounded(.up))) }
        return .init(account: id, reason: "unavailable")
    }

    private func claudeSkip(_ store: ClaudeUsageStore) -> RefreshReport.Skip {
        let id = store.account.rawValue
        if !store.isEnabled { return .init(account: id, reason: "disabled") }
        if store.isPausedAfterActivity { return .init(account: id, reason: "paused") }
        if store.row.isRefreshing { return .init(account: id, reason: "refreshing") }
        if !store.availability.isVisible { return .init(account: id, reason: "not set up") }
        if let left = store.cooldownRemaining { return .init(account: id, reason: "cooldown", secondsLeft: Int(left.rounded(.up))) }
        return .init(account: id, reason: "unavailable")
    }

    // MARK: - status

    public func status() -> StatusReport? {
        guard let threads else { return nil }
        let failed = threads.powerAssertion.failure != nil
        let decision = threads.keepAwakeDecision
        let counts = AttentionCounts(threads.threads)
        return StatusReport(
            awake: decision.hold && !failed,
            reason: AwakeLine.text(decision: decision, failed: failed, now: now(), hold: threads.hold),
            agents: .init(working: counts.working, waiting: counts.waiting, unknown: counts.unknown),
            t3: .init(healthy: threads.health.isHealthy, error: threads.health.errorDescription),
            sleep: pendingSleep()
        )
    }

    // MARK: - sleep (1.1 phase 2)

    static let sleepOffText = "agent sleep is off; turn on Settings › Keep Awake › Sleep › Let agents put the Mac to sleep"

    public func sleep(_ request: CLIRequest) -> CLIResponse {
        guard let threads else { return CLIResponse(error: "Agent status unavailable") }
        let controller = threads.releaseSleep
        guard let action = request.sleep else { return CLIResponse(error: "sleep needs now, when-done or cancel") }
        if action == .cancel {
            let pending = controller.agent.request != nil
            controller.cancelAgentSleep("vigil sleep cancel")
            return CLIResponse(sleep: SleepReport(cancelled: pending))
        }
        guard threads.agentSleepEnabled else {
            cliLog.notice("agent sleep: refused: setting off")
            return CLIResponse(refused: Self.sleepOffText)
        }
        let match = request.cwd.map { AgentSleepRule.match(cwd: $0, threads: threads.threads) } ?? .none
        let sleepRequest: AgentSleepRule.Request
        if action == .now {
            if case .one(let thread) = match { sleepRequest = .init(.now, title: thread.title) } else { sleepRequest = .init(.now) }
        } else if let id = request.thread {
            guard let thread = threads.threads.first(where: { $0.threadId == id }) else {
                cliLog.notice("agent sleep: rejected: unknown thread")
                return CLIResponse(error: "No T3 thread \(id)")
            }
            sleepRequest = .init(.whenDone(threadID: id), title: thread.title)
        } else {
            switch match {
            case .one(let thread):
                sleepRequest = .init(.whenDone(threadID: thread.threadId), title: thread.title)
            case .none:
                cliLog.notice("agent sleep: rejected: no working thread matches the folder")
                return CLIResponse(error: "No working T3 thread is in this folder; pass --thread <id>")
            case .several(let ids):
                cliLog.notice("agent sleep: rejected: \(ids.count, privacy: .public) working threads match the folder")
                return CLIResponse(error: "\(ids.count) working T3 threads are in this folder (\(ids.joined(separator: ", "))); pass --thread <id>")
            }
        }
        controller.requestAgentSleep(sleepRequest, now: now())
        return CLIResponse(sleep: SleepReport(pending: pendingSleep()))
    }

    // MARK: - hold

    /// Sets the same right-now hold as the panel's Keep awake menu; the policy (battery cutoff,
    /// expiry, notifications) treats it exactly the same. A new hold replaces the current one.
    public func hold(_ request: CLIRequest) -> CLIResponse {
        guard let threads else { return CLIResponse(error: "Agent status unavailable") }
        let date = now()
        switch request.hold {
        case nil:
            return CLIResponse(error: "hold needs start, cancel or status")
        case _ where request.sleepAtEnd != nil && (request.hold != .start || (request.seconds == nil && request.until == nil)):
            return CLIResponse(error: "--sleep and --no-sleep need a timed hold: a duration or until <time>")
        case .status:
            return CLIResponse(hold: holdReport())
        case .cancel:
            let active = threads.hold != .automatic
            // PS1a: every cancel drops a pending or armed hold-end sleep, even after the hold expired.
            let pending = threads.holdEndSleepPending
            threads.cancelHoldEndSleep("hold cancelled")
            if active { threads.hold = .automatic }
            cliLog.notice("hold: cancelled (was active: \(active, privacy: .public), sleep pending: \(pending, privacy: .public))")
            return CLIResponse(hold: holdReport(cancelled: active))
        case .start:
            if let until = request.until {
                // The next clock time is up to a calendar day away: 25 h on the evening before clocks go back.
                let latest = max(date.addingTimeInterval(TimeInterval(HoldInput.maxSeconds)),
                                 calendar.date(byAdding: .day, value: 1, to: date) ?? date)
                guard until > date, until <= latest else {
                    return CLIResponse(error: "The hold must end within the next 24 h")
                }
                threads.setHold(.until(until), sleepAtEnd: request.sleepAtEnd)
            } else if let seconds = request.seconds {
                guard (1...HoldInput.maxSeconds).contains(seconds) else { return CLIResponse(error: "A hold lasts 1 s to 24 h") }
                threads.setHold(.until(date.addingTimeInterval(TimeInterval(seconds))), sleepAtEnd: request.sleepAtEnd)
            } else {
                threads.hold = .untilDismissed
            }
            let sleep = request.sleepAtEnd.map { $0 ? "on" : "off" } ?? "setting"
            cliLog.notice("hold: started from the CLI (sleep at end: \(sleep, privacy: .public))")
            return CLIResponse(hold: holdReport())
        }
    }

    func holdReport(cancelled: Bool? = nil) -> HoldReport? {
        guard let threads, let status = status() else { return nil }
        let kind: String, until: Date?
        switch threads.hold {
        case .automatic: (kind, until) = ("automatic", nil)
        case .untilDismissed: (kind, until) = ("untilDismissed", nil)
        case .untilLidOpens: (kind, until) = ("untilLidOpens", nil)
        case .until(let date): (kind, until) = ("until", date)
        }
        let left = until.map { Int(max(0, $0.timeIntervalSince(now())).rounded()) }
        return HoldReport(kind: kind, until: until, secondsLeft: left, awake: status.awake, reason: status.reason, cancelled: cancelled,
                          sleepAtEnd: threads.sleepAtHoldEnd, sleepPending: threads.holdEndSleepPending ? true : nil)
    }

    public func pendingSleep() -> PendingSleep? {
        guard let threads else { return nil }
        switch threads.releaseSleep.agent.phase {
        case .idle:
            return nil
        case .waiting(let request):
            return PendingSleep(kind: "when-done", phase: "waiting", thread: request.threadID, title: request.displayTitle)
        case .counting(let request, _, let endsAt):
            return PendingSleep(kind: request.threadID == nil ? "now" : "when-done", phase: "countdown",
                                thread: request.threadID, title: request.displayTitle,
                                secondsLeft: AgentSleepRule.secondsLeft(endsAt, now: now()))
        }
    }
}
