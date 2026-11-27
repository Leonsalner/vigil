import Foundation

public struct CLIResult: Equatable, Sendable {
    public var stdout: String
    public var stderr: String
    public var code: Int32

    public init(stdout: String = "", stderr: String = "", code: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.code = code
    }
}

/// Parses arguments, talks to the app and formats output. Everything outside is injected so
/// tests run it against an in-process server.
public struct CLIRunner {
    public var send: (CLIRequest) throws -> CLIResponse
    public var cacheURL: URL
    public var t3SettingsURL: URL
    public var userHome: URL
    /// The second accounts' folders when Vigil isn't running (read from Vigil's defaults).
    public var fallbackFolders: () -> [String: URL]
    public var executablePath: String
    /// Sent with `sleep` so Vigil can find the caller's T3 thread.
    public var cwd: String
    public var now: () -> Date
    public var sleep: (TimeInterval) -> Void
    public var waitLimit: TimeInterval = 60
    /// Reads `vigil hold until <time>` and prints hold times.
    public var calendar: Calendar = .current

    public init(
        send: @escaping (CLIRequest) throws -> CLIResponse,
        cacheURL: URL = CachedLimits.defaultURL,
        t3SettingsURL: URL = T3Instances.defaultSettingsURL,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        fallbackFolders: @escaping () -> [String: URL],
        executablePath: String,
        cwd: String = FileManager.default.currentDirectoryPath,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.send = send
        self.cacheURL = cacheURL
        self.t3SettingsURL = t3SettingsURL
        self.userHome = userHome
        self.fallbackFolders = fallbackFolders
        self.executablePath = executablePath
        self.cwd = cwd
        self.now = now
        self.sleep = sleep
    }

    public var usage: String {
        """
        vigil — ask Vigil about usage limits and agents, and keep the Mac awake

        Usage:
          vigil limits [<account|provider>…] [--full] [--json]
                                                      Limits and pace per account (cached values if Vigil isn't running);
                                                      --full adds both pace projections per limit;
                                                      names: \(CLIAccounts.filterNames.joined(separator: ", "))
                                                      (codex or claude alone means both accounts)
          vigil reset <codex|codex1|codex2> [--force] [--json]
                                                      Ask to use a banked reset (refresh up to 60 s, prompt up to 10 min);
                                                      --force needs the opt-in switch in Settings › Accounts
          vigil refresh [<account|provider>…] [--wait] [--json]
                                                      Refresh now (15 s cooldown); same names as limits; --wait waits up to 60 s,
                                                      then prints those limits
          vigil status [--json]                       Whether Vigil keeps the Mac awake, agent counts, T3 health,
                                                      any pending sleep request
          vigil sleep now                             Put the Mac to sleep after a 15 s countdown
          vigil sleep when-done [--thread <id>]       Sleep once this thread finishes and no other agent works;
                                                      the thread defaults to the one working in this folder
          vigil sleep cancel                          Cancel a sleep request
          vigil hold                                  Keep the Mac awake until you cancel (the panel's Until I dismiss)
          vigil hold <duration>                       Keep it awake for 90s, 30m, 2h or 1h30m (up to 24 h; a bare
                                                      number is minutes)
          vigil hold until <time>                     Keep it awake until 18:30 or 6:30pm (a time already past
                                                      today means tomorrow)
          vigil hold <duration|until <time>> --sleep|--no-sleep
                                                      Sleep (or not) when this timed hold ends, if you're away and
                                                      agents are done; overrides Settings for this hold
          vigil hold status                           The current hold and when it ends
          vigil hold cancel                           End the hold and return to Automatic

        Sleep commands need Settings › Keep Awake › Sleep › Let agents put the Mac to sleep. Any keyboard
        or mouse input during the countdown cancels it.

        A hold is the same one the panel's Keep awake menu sets; a new hold replaces the current
        one. The battery cutoff setting still applies.

        Accounts: \(CLIAccounts.all.joined(separator: ", ")) (agy is short for antigravity)
        Exit codes: 0 ok · 1 usage error · 2 Vigil not running · 3 refused
        Path: \(executablePath)

        """
    }

    public func run(_ arguments: [String]) -> CLIResult {
        guard let command = arguments.first else { return CLIResult(stderr: usage, code: CLIExit.usage) }
        if command == "sleep" { return sleepCommand(Array(arguments.dropFirst())) }
        if command == "reset" { return resetCommand(Array(arguments.dropFirst())) }
        if command == "hold" { return holdCommand(Array(arguments.dropFirst())) }
        var json = false, wait = false, full = false
        var account: String?
        var filters: [String] = []
        var rest = Array(arguments.dropFirst())
        while !rest.isEmpty {
            let flag = rest.removeFirst()
            switch flag {
            case "--json": json = true
            case "--full" where command == "limits": full = true
            case "--wait" where command == "refresh": wait = true
            // Still accepted, though no longer in the help: one exact id (`codex` is Codex 1 only).
            case "--account" where command == "refresh":
                guard let value = rest.first.map(CLIAccounts.canonical), CLIAccounts.all.contains(value) else {
                    return usageError("--account needs one of: \(CLIAccounts.all.joined(separator: ", ")) (or agy)")
                }
                account = value
                rest.removeFirst()
            case "--help", "-h": return CLIResult(stdout: usage, code: CLIExit.ok)
            case let name where (command == "limits" || command == "refresh") && !name.hasPrefix("-"):
                guard let matches = CLIAccounts.matching(name) else {
                    return CLIResult(stderr: "vigil: Unknown name \(name); valid names: \(CLIAccounts.filterNames.joined(separator: ", "))\n",
                                     code: CLIExit.usage)
                }
                filters += matches
            default: return usageError("Unknown option \(flag)")
            }
        }
        if account != nil, !filters.isEmpty { return usageError("Use account names or --account, not both") }
        switch command {
        case "--help", "-h", "help": return CLIResult(stdout: usage, code: CLIExit.ok)
        case "limits": return limits(json: json, full: full, filters: filters)
        case "refresh": return refresh(account: account, names: filters, wait: wait, json: json)
        case "status": return status(json: json)
        default: return usageError("Unknown command \(command)")
        }
    }

    private func usageError(_ message: String) -> CLIResult {
        CLIResult(stderr: "vigil: \(message)\n\n\(usage)", code: CLIExit.usage)
    }

    private enum Reply {
        case response(CLIResponse)
        case notRunning
        case failed(String, Int32)
    }

    private func call(_ request: CLIRequest) -> Reply {
        do {
            let response = try send(request)
            if let error = response.error { return .failed(error, CLIExit.usage) }
            if let refused = response.refused { return .failed("refused: \(refused)", CLIExit.refused) }
            return .response(response)
        } catch CLIClientError.notRunning {
            return .notRunning
        } catch CLIClientError.refused {
            return .failed("Vigil refused the request", CLIExit.refused)
        } catch CLIClientError.failed(let message) {
            return .failed(message, CLIExit.notRunning)
        } catch {
            return .failed("\(error)", CLIExit.notRunning)
        }
    }

    private static let notRunningText = "vigil: Vigil isn’t running\n"

    func limits(json: Bool, full: Bool = false, filters: [String] = []) -> CLIResult {
        switch call(CLIRequest(.limits)) {
        case .response(let response):
            guard let report = response.limits else { return CLIResult(stderr: "vigil: empty response\n", code: CLIExit.notRunning) }
            return CLIResult(stdout: render(report, json: json, full: full, filters: filters), code: CLIExit.ok)
        case .failed(let message, let code):
            return CLIResult(stderr: "vigil: \(message)\n", code: code)
        case .notRunning:
            let instances = T3Instances.map(settingsURL: t3SettingsURL, accountFolders: fallbackFolders(), userHome: userHome)
            guard let report = CachedLimits.report(cacheURL: cacheURL, now: now(), t3Instances: instances) else {
                return CLIResult(stderr: "vigil: Vigil isn’t running and there are no cached limits\n", code: CLIExit.notRunning)
            }
            return CLIResult(stdout: render(report, json: json, full: full, filters: filters), code: CLIExit.ok)
        }
    }

    /// `names` are account ids from `CLIAccounts.matching`: one request each, in display order,
    /// merged into one report. No names and no `account` refreshes every account in one request.
    func refresh(account: String?, names: [String] = [], wait: Bool, json: Bool) -> CLIResult {
        let ids: [String?] = if let account { [account] } else if names.isEmpty { [nil] } else { CLIAccounts.all.filter(names.contains) }
        var report = RefreshReport(started: [], skipped: [])
        for id in ids {
            switch call(CLIRequest(.refresh, account: id)) {
            case .response(let response):
                guard let refresh = response.refresh else { return CLIResult(stderr: "vigil: empty response\n", code: CLIExit.notRunning) }
                report.started += refresh.started
                report.skipped += refresh.skipped
            case .failed(let message, let code): return CLIResult(stderr: "vigil: \(message)\n", code: code)
            case .notRunning: return CLIResult(stderr: Self.notRunningText, code: CLIExit.notRunning)
            }
        }
        let passiveOnly = report.started.isEmpty && !report.skipped.isEmpty && report.skipped.allSatisfy { $0.reason == "passive" }
        guard wait, !report.started.isEmpty || passiveOnly else {
            let code = report.started.isEmpty ? CLIExit.refused : CLIExit.ok
            return CLIResult(stdout: json ? Self.encode(report) : CLIText.refresh(report), code: code)
        }
        let pending = passiveOnly ? report.skipped.map(\.account) : report.started
        let deadline = now().addingTimeInterval(waitLimit)
        var latest: LimitsReport?
        repeat {
            sleep(1)
            let response: CLIResponse
            switch call(CLIRequest(.limits)) {
            case .response(let reply): response = reply
            case .failed(let message, let code): return CLIResult(stderr: "vigil: \(message)\n", code: code)
            case .notRunning: return CLIResult(stderr: Self.notRunningText, code: CLIExit.notRunning)
            }
            guard let limits = response.limits else {
                return CLIResult(stderr: "vigil: empty response\n", code: CLIExit.notRunning)
            }
            latest = limits
            if !limits.accounts.contains(where: { pending.contains($0.id) && $0.refreshing }) { break }
        } while now() < deadline
        // Named accounts print only themselves, as `limits <names>` does.
        if !names.isEmpty { latest?.accounts.removeAll { !names.contains($0.id) } }
        let limits = latest.map { render($0, json: json, filters: names) } ?? ""
        if json {
            let both = WaitOutput(refresh: report, limits: latest)
            return CLIResult(stdout: Self.encode(both), code: CLIExit.ok)
        }
        return CLIResult(stdout: CLIText.refresh(report) + "\n" + limits, code: CLIExit.ok)
    }

    private struct WaitOutput: Encodable {
        let refresh: RefreshReport
        let limits: LimitsReport?
    }

    func status(json: Bool) -> CLIResult {
        switch call(CLIRequest(.status)) {
        case .response(let response):
            guard let status = response.status else { return CLIResult(stderr: "vigil: empty response\n", code: CLIExit.notRunning) }
            return CLIResult(stdout: json ? Self.encode(status) : CLIText.status(status), code: CLIExit.ok)
        case .failed(let message, let code): return CLIResult(stderr: "vigil: \(message)\n", code: code)
        case .notRunning: return CLIResult(stderr: Self.notRunningText, code: CLIExit.notRunning)
        }
    }

    func resetCommand(_ arguments: [String]) -> CLIResult {
        var account: String?, force = false, json = false
        for argument in arguments {
            switch argument {
            case "--force": force = true
            case "--json": json = true
            case "--help", "-h": return CLIResult(stdout: usage, code: CLIExit.ok)
            case let name where !name.hasPrefix("-") && account == nil: account = name
            default: return CLIResult(stderr: "vigil: Unknown option \(argument)\n", code: 2)
            }
        }
        guard let account else { return CLIResult(stderr: "Name one Codex account\n", code: 2) }
        if account == "claude" || account == "claude1" || account == "claude2" {
            return CLIResult(stderr: "Claude has no banked resets\n", code: 2)
        }
        if CLIAccounts.canonical(account) == "antigravity" { return CLIResult(stderr: "Antigravity has no banked resets\n", code: 2) }
        if account == "devin" { return CLIResult(stderr: "Devin has no banked resets\n", code: 2) }
        guard ["codex", "codex1", "codex2"].contains(account) else {
            return CLIResult(stderr: "vigil: Unknown name \(account); name one Codex account: codex, codex1, codex2\n", code: 2)
        }
        switch call(CLIRequest(.reset, account: account == "codex1" ? "codex" : account, force: force)) {
        case .response(let response):
            guard let report = response.reset else { return CLIResult(stderr: "vigil: empty response\n", code: CLIExit.notRunning) }
            return CLIResult(stdout: json ? Self.encode(report) : report.message + "\n", code: report.success ? 0 : 1)
        case .failed(let message, let code): return CLIResult(stderr: "vigil: \(message)\n", code: code)
        case .notRunning: return CLIResult(stderr: Self.notRunningText, code: CLIExit.notRunning)
        }
    }

    func sleepCommand(_ arguments: [String]) -> CLIResult {
        var rest = arguments
        if let word = rest.first, ["--help", "-h", "help"].contains(word) { return CLIResult(stdout: usage, code: CLIExit.ok) }
        guard let word = rest.first, let action = CLIRequest.SleepAction(rawValue: word) else {
            return usageError("sleep needs now, when-done or cancel")
        }
        rest.removeFirst()
        var thread: String?
        while !rest.isEmpty {
            let flag = rest.removeFirst()
            switch flag {
            case "--thread" where action == .whenDone:
                guard let value = rest.first, !value.isEmpty, !value.hasPrefix("--") else { return usageError("--thread needs a T3 thread id") }
                thread = value
                rest.removeFirst()
            case "--help", "-h": return CLIResult(stdout: usage, code: CLIExit.ok)
            default: return usageError("Unknown option \(flag)")
            }
        }
        let request = CLIRequest(.sleep, sleep: action, thread: thread, cwd: cwd)
        switch call(request) {
        case .response(let response):
            guard let report = response.sleep else { return CLIResult(stderr: "vigil: empty response\n", code: CLIExit.notRunning) }
            return CLIResult(stdout: CLIText.sleep(action, report), code: CLIExit.ok)
        case .failed(let message, let code):
            if action == .cancel { return CLIResult(stderr: "vigil: \(message)\n", code: CLIExit.ok) }
            return CLIResult(stderr: "vigil: \(message)\n", code: code)
        case .notRunning:
            if action == .cancel { return CLIResult(stdout: "Vigil isn’t running, so there’s no sleep request.\n", code: CLIExit.ok) }
            return CLIResult(stderr: Self.notRunningText, code: CLIExit.notRunning)
        }
    }

    func holdCommand(_ arguments: [String]) -> CLIResult {
        if let word = arguments.first, ["--help", "-h", "help"].contains(word) { return CLIResult(stdout: usage, code: CLIExit.ok) }
        var request = CLIRequest(.hold, hold: .start)
        // PS1a: `--sleep` / `--no-sleep` may go anywhere; strip them before reading the duration or time.
        let sleep = arguments.contains("--sleep"), noSleep = arguments.contains("--no-sleep")
        let arguments = arguments.filter { $0 != "--sleep" && $0 != "--no-sleep" }
        if sleep, noSleep { return usageError("Use --sleep or --no-sleep, not both") }
        if sleep || noSleep {
            guard let first = arguments.first, first != "cancel", first != "status" else {
                return usageError("--sleep and --no-sleep need a timed hold: a duration or until <time>")
            }
            request.sleepAtEnd = sleep
        }
        switch arguments.first {
        case nil: break
        case "cancel", "status":
            guard arguments.count == 1 else { return usageError("Unknown option \(arguments[1])") }
            request.hold = arguments[0] == "cancel" ? .cancel : .status
        case "until", "--until":
            let text = arguments.dropFirst().joined(separator: " ")
            guard let until = HoldInput.clock(text, now: now(), calendar: calendar) else {
                return usageError("Can’t read the time “\(text)”; use 24-hour 18:30, or 6:30pm")
            }
            request.until = until
        default:
            let text = arguments.dropFirst(arguments.first == "for" ? 1 : 0).joined(separator: " ")
            guard let seconds = HoldInput.seconds(text) else {
                return usageError("Can’t read the duration “\(text)”; use 90s, 30m, 2h or 1h30m, up to 24 h")
            }
            request.seconds = seconds
        }
        switch call(request) {
        case .response(let response):
            guard let report = response.hold else { return CLIResult(stderr: "vigil: empty response\n", code: CLIExit.notRunning) }
            return CLIResult(stdout: CLIText.hold(request.hold ?? .start, report, now: now(), calendar: calendar), code: CLIExit.ok)
        case .failed(let message, let code):
            return CLIResult(stderr: "vigil: \(message)\n", code: code)
        case .notRunning:
            if request.hold == .cancel { return CLIResult(stdout: "Vigil isn’t running, so there’s no hold.\n", code: CLIExit.ok) }
            return CLIResult(stderr: Self.notRunningText, code: CLIExit.notRunning)
        }
    }

    private func render(_ report: LimitsReport, json: Bool, full: Bool = false, filters: [String] = []) -> String {
        var report = report
        if !filters.isEmpty { report.accounts.removeAll { !filters.contains($0.id) } }
        return json ? Self.encode(report) : CLIText.limits(report, now: now(), full: full, compactEmpty: !filters.isEmpty)
    }

    static func encode<T: Encodable>(_ value: T) -> String {
        guard let data = try? CLIJSON.encoder(pretty: true).encode(value) else { return "{}\n" }
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}

/// Plain-text output.
public enum CLIText {
    /// One line per limit by default: what an agent needs to pick an account. `full` adds both
    /// pace projections under each limit.
    public static func limits(_ report: LimitsReport, now: Date, full: Bool = false, compactEmpty: Bool = false) -> String {
        var lines: [String] = []
        if !report.vigilRunning { lines.append("Vigil isn’t running · showing cached limits") }
        for account in report.accounts {
            var name = account.id
            if let instances = account.t3Instances, !instances.isEmpty { name += " (T3: \(instances.joined(separator: ", ")))" }
            if compactEmpty, account.windows.isEmpty, account.unavailableBuckets?.isEmpty != false {
                let reason = account.status == .disabled ? "off" : account.error?.lowercased() ?? "no reading yet"
                let age = account.id == "devin" ? account.ageSeconds.map { " · updated \(duration(TimeInterval($0))) ago" } ?? "" : ""
                lines.append("\(account.id) · \(reason)\(age)")
                appendBankedResets(account, to: &lines)
                continue
            }
            var parts = [account.status.rawValue]
            if account.refreshing { parts.append("refreshing") }
            if let age = account.ageSeconds { parts.append("updated \(duration(TimeInterval(age))) ago") }
            if let error = account.error { parts.append(error) }
            lines.append("\(name) · \(parts.joined(separator: " · "))")
            appendBankedResets(account, to: &lines)
            for bucket in account.unavailableBuckets ?? [] { lines.append("  \(bucket.displayName): \(bucket.reason)") }
            for window in account.windows {
                var text = "  \(label(window)) \(percent(window.usedPercent)) used"
                if let pace = window.pace {
                    if full {
                        text += " · \(pace.position.text)"
                    } else {
                        if let short = pace.position.short { text += " · \(short)" }
                        if let outlook = outlook(pace) { text += " · \(outlook)" }
                    }
                }
                if !full, let learned = window.learnedForecast?.short { text += " · \(learned)" }
                if let reset = window.resetsAt { text += " · resets in \(duration(reset.timeIntervalSince(now)))" }
                let seen = now.timeIntervalSince(window.observedAt)
                if let age = account.ageSeconds, seen > TimeInterval(age) + 60 { text += " · seen \(duration(seen)) ago" }
                lines.append(text)
                if full, let pace = window.pace {
                    for projection in [pace.average, pace.recent] {
                        lines.append("    \(projection.label): \(projectionText(projection))")
                    }
                }
                if full, let learned = window.learnedForecast { lines.append("    learned: \(learned.full)") }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func appendBankedResets(_ account: AccountLimits, to lines: inout [String]) {
        guard let resets = account.bankedResets, resets.count > 0 else { return }
        let expiry = resets.soonestExpiry.map { " (soonest expires \(clock($0)))" } ?? ""
        lines.append("  banked resets: \(resets.count)\(expiry)")
    }

    /// The compact line's outlook: the earlier run-out of the two projections, else the most
    /// telling other state; nothing when neither projection is available.
    static func outlook(_ pace: WindowPace) -> String? {
        let projections = [pace.average, pace.recent]
        if let first = projections.compactMap({ $0.state == .runsOut ? $0.runsOutAt : nil }).min() {
            return "runs out ~\(clock(first))"
        }
        let states = projections.map(\.state)
        if states.contains(.limitReached) { return "limit reached" }
        if states.contains(.aroundReset) { return "limit around reset" }
        if states.contains(.lasts) { return "lasts to reset" }
        return nil
    }

    static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE HH:mm"
        return formatter.string(from: date)
    }

    private static func projectionText(_ projection: WindowPace.Projection) -> String {
        switch projection.state {
        case .runsOut:
            guard let date = projection.runsOutAt else { return "Not available for this reading" }
            return "runs out ~\(clock(date))"
        case .aroundReset: return "Reaches the limit around reset"
        case .lasts: return "Lasts until reset · ~\(Int((projection.remainingPercent ?? 0).rounded()))% left"
        case .limitReached: return "Limit reached"
        case .resetDue: return "Reset due · awaiting refresh"
        case .unavailable: return "Not available for this reading"
        case .tooEarly: return "Too early in this window"
        case .collecting: return "Collecting history"
        case .tooLittle: return "Too little measured change"
        case .invalidated: return "Not available this window · \(projection.reason ?? "Usage baseline changed")"
        }
    }

    public static func refresh(_ report: RefreshReport) -> String {
        var lines = ["Started: \(report.started.isEmpty ? "none" : report.started.joined(separator: ", "))"]
        if !report.skipped.isEmpty {
            let skipped = report.skipped.map { skip in
                skip.secondsLeft.map { "\(skip.account) (\(skip.reason), \($0)s left)" } ?? "\(skip.account) (\(skip.reason))"
            }
            lines.append("Skipped: \(skipped.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func status(_ report: StatusReport) -> String {
        let agents = report.agents
        return """
        Awake: \(report.awake ? "yes" : "no") · \(report.reason)
        Agents: \(agents.working) working · \(agents.waiting) waiting · \(agents.unknown) unknown
        T3: \(report.t3.healthy ? "healthy" : "not healthy · \(report.t3.error ?? "unknown error")")

        """ + (report.sleep.map { "Sleep: \(pendingSleep($0))\n" } ?? "")
    }

    /// "in 12 s · requested by Fix tests" or "when Fix tests finishes".
    public static func pendingSleep(_ pending: PendingSleep) -> String {
        if pending.phase == "countdown" {
            return "in \(pending.secondsLeft ?? 0) s · requested by \(pending.title)"
        }
        return "when \(pending.title) finishes"
    }

    public static func sleep(_ action: CLIRequest.SleepAction, _ report: SleepReport) -> String {
        switch action {
        case .cancel:
            return report.cancelled == true ? "Cancelled the sleep request.\n" : "No sleep request to cancel.\n"
        case .now:
            return "The Mac sleeps in \(report.pending?.secondsLeft ?? 15) s. Any keyboard or mouse input, the Vigil panel or vigil sleep cancel stops it.\n"
        case .whenDone:
            let title = report.pending?.title ?? "this thread"
            return "The Mac sleeps 15 s after \(title) finishes, once no other agent is working. vigil sleep cancel or the Vigil panel stops it.\n"
        }
    }

    /// "Keeping awake until 18:30 (1 h 12 min)." plus the awake line when the hold isn't holding.
    public static func hold(_ action: CLIRequest.HoldAction, _ report: HoldReport, now: Date, calendar: Calendar = .current) -> String {
        if action == .cancel {
            return report.cancelled == true ? "Hold cancelled; back to Automatic.\n" : "No hold to cancel; Vigil is on Automatic.\n"
        }
        let line: String
        switch report.kind {
        case "untilDismissed": line = "Keeping awake until you cancel (vigil hold cancel)."
        case "untilLidOpens": line = "Keeping awake until the lid opens."
        case "until":
            guard let until = report.until else { return "Keeping awake.\n" }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "HH:mm"
            let day = calendar.isDate(until, inSameDayAs: now) ? "" : "tomorrow "
            let left = holdDuration(report.secondsLeft.map(TimeInterval.init) ?? until.timeIntervalSince(now))
            line = "Keeping awake until \(day)\(formatter.string(from: until)) (\(left)\(action == .status ? " left" : ""))."
        default:
            let pending = report.sleepPending == true ? "Sleep is pending for when agents finish, if you’re still away.\n" : ""
            return "No hold; Vigil is on Automatic · \(report.reason)\n" + pending
        }
        let sleep = report.sleepAtEnd == true ? "Sleep is on for when this hold ends, if you’re away and agents are done.\n" : ""
        return (report.awake ? line + "\n" : "\(line)\nNot holding right now: \(report.reason)\n") + sleep
    }

    /// "45 s", "1 min 30 s", "30 min", "1 h 12 min": seconds only under an hour.
    static func holdDuration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds.rounded()))
        if total < 60 { return "\(total) s" }
        let hours = total / 3600, minutes = total % 3600 / 60, rest = total % 60
        var parts: [String] = []
        if hours > 0 { parts.append("\(hours) h") }
        if minutes > 0 { parts.append("\(minutes) min") }
        if hours == 0, rest > 0 { parts.append("\(rest) s") }
        return parts.joined(separator: " ")
    }

    static func label(_ window: WindowLimits) -> String {
        switch window.kind {
        case "fiveHour": "5h"
        case "weekly": "weekly"
        case "bucket": window.displayName ?? window.bucketID ?? "bucket"
        default: window.model.map { "\($0) weekly" } ?? "model"
        }
    }

    static func percent(_ value: Double) -> String {
        value.rounded() == value ? "\(Int(value))%" : String(format: "%.1f%%", value)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds.rounded()))
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 48 { return minutes % 60 == 0 ? "\(hours)h" : "\(hours)h \(minutes % 60)m" }
        return hours % 24 == 0 ? "\(hours / 24)d" : "\(hours / 24)d \(hours % 24)h"
    }
}
