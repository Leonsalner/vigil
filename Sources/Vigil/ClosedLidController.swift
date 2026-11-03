import Foundation
import os

/// Closed-lid status comes from `pmset -g` readback after each change.
public enum ClosedLidState: Equatable, Sendable {
    case off
    case inactive
    case active
    case setupNeeded
    case unavailable(String)

    public var displayLine: String? {
        switch self {
        case .off: return nil
        case .inactive: return "Closed lid: ready"
        case .active: return "Closed lid: protected"
        case .setupNeeded: return "Closed lid: setup needed"
        case .unavailable(let reason): return "Closed lid: unavailable (\(reason))"
        }
    }

    public var needsAttention: Bool {
        switch self {
        case .setupNeeded, .unavailable: return true
        default: return false
        }
    }
}

let closedLidLog = Logger(subsystem: "com.leon.vigil", category: "closedLid")

/// Writes through `sudo -n` with the one sudoers rule, which the user installs from the copied
/// Terminal command or lets Vigil install through the macOS admin prompt after confirming
/// (SU1, `ClosedLidSetup`). The controller itself never installs anything or prompts for sudo.
@MainActor
public final class ClosedLidController: ObservableObject {
    public typealias Run = (_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: Data)

    /// The one sudoers rule Vigil needs, for a standard macOS account name; nil for any other
    /// name, so nothing typed into a shell can break out of the quoted rule.
    public nonisolated static func sudoersRule(user: String) -> String? {
        guard user.wholeMatch(of: /[a-z_][a-z0-9_.-]*/) != nil else { return nil }
        return "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0"
    }

    @Published public private(set) var state: ClosedLidState = .off
    /// Counts protected releases: a hold ended and `disablesleep 0` read back off (CL6).
    @Published public private(set) var releaseCount = 0
    /// Turning sleep back on (protection off, hold ended, quit) did not read back off.
    /// Cleared by any later readback of off.
    @Published public private(set) var restoreFailed = false
    public static let restoreFailedLine = "Sleep may still be disabled — run sudo pmset -a disablesleep 0 in Terminal"
    public var enabled = false {
        didSet {
            guard enabled != oldValue else { return }
            reconcile(restoring: oldValue)
            resetRetryBackoff()
        }
    }
    /// SleepDisabled read back off. Setup needed with sudo missing can still read off; a sleep request may go ahead.
    public var sleepReadsOff: Bool { state == .inactive || state == .setupNeeded && lastReadOff }

    private let run: Run
    private let notice: (String) -> Void
    /// The last tick re-apply logged; an identical repeat on the next tick stays out of the log.
    private var lastReapplyLog: String?
    private var wantsHold = false
    private var lastReadOff = false
    private var timer: DispatchSourceTimer?
    /// Ticks in a row that ended in setup needed; the quiet sudo retry slows as they grow.
    private var setupNeededTicks = 0
    private var timerInterval = 15

    public init(
        run: @escaping Run = ClosedLidController.defaultRun,
        notice: ((String) -> Void)? = nil
    ) {
        self.run = run
        self.notice = notice ?? { closedLidLog.notice("\($0, privacy: .public)") }
        // shortcut: a crash leaves sleep disabled until relaunch; upgrade if crash recovery is needed.
        reconcile()
    }

    /// The real sudo/pmset only inside the packaged app. `swift test` and bare binaries get a run
    /// that changes nothing; before this, every test-built ThreadStore wrote `disablesleep 0` and
    /// dropped the live app's closed-lid hold.
    public nonisolated static func defaultRun(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: Data) {
        guard NotificationClients.isPackagedApp(bundleID: Bundle.main.bundleIdentifier, path: Bundle.main.bundlePath) else {
            return (status: 1, output: Data())
        }
        return try productionRun(executable, arguments)
    }

    public nonisolated static func productionRun(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: Data) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    /// Shown instead of a setup command when `sudoersRule(user:)` refuses the account name.
    public nonisolated static let badUserNameLine = "Setup needs a standard macOS account name"

    /// The app copies this command; the user runs it once in Terminal. It checks the rule
    /// before installing it. nil when the account name can't go into a rule.
    public nonisolated static func setupCommand(user: String = NSUserName()) -> String? {
        guard let rule = sudoersRule(user: user) else { return nil }
        return "t=$(mktemp) && echo '\(rule)' > \"$t\" && sudo visudo -cf \"$t\" && sudo install -m 0440 -o root -g wheel \"$t\" /etc/sudoers.d/vigil-pmset; rm -f \"$t\""
    }

    public func startTimer() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + .seconds(timerInterval), repeating: .seconds(timerInterval))
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        source.resume()
        timer = source
    }

    public func update(wantsHold: Bool) {
        guard wantsHold != self.wantsHold else { return }
        self.wantsHold = wantsHold
        // Feature off: the value stays 0, so a hold change has nothing to write (B52).
        guard enabled else { return }
        reconcile(restoring: !wantsHold)
        if !wantsHold, enabled, state == .inactive { releaseCount += 1 }
    }

    /// While setup is needed: 15 s for the first 2 min, then 30 s until 5 min, then 60 s.
    nonisolated static func retryInterval(setupNeededTicks: Int) -> Int {
        setupNeededTicks < 8 ? 15 : setupNeededTicks < 14 ? 30 : 60
    }

    /// Seconds between ticks from now on.
    var tickInterval: Int { timerInterval }

    /// Check Again, or right after the admin step: writes now instead of waiting for a tick,
    /// and returns to 15 s retries. Nothing happens while protection is off.
    public func recheck() {
        guard enabled else { return }
        reconcile()
        resetRetryBackoff()
    }

    /// Back to 15 s retries (protection toggled, Settings opened).
    public func resetRetryBackoff() {
        setupNeededTicks = 0
        rescheduleIfNeeded()
    }

    private func rescheduleIfNeeded() {
        let next = Self.retryInterval(setupNeededTicks: setupNeededTicks)
        guard next != timerInterval else { return }
        timerInterval = next
        timer?.schedule(deadline: .now() + .seconds(next), repeating: .seconds(next))
    }

    public func tick() {
        // A write that works (or anything but setup needed) returns to 15 s.
        defer {
            setupNeededTicks = state == .setupNeeded ? setupNeededTicks + 1 : 0
            rescheduleIfNeeded()
        }
        // Feature off: never re-apply or report; another app's or the user's 1 is theirs (B52).
        guard enabled else {
            setState(.off)
            lastReapplyLog = nil
            // Read only, so a manual fix clears the warning.
            if restoreFailed { _ = readback() }
            return
        }
        // A readback of 0 with no hold doesn't prove sudo works; only a write that succeeds clears setup needed.
        let setupNeeded = state == .setupNeeded
        refreshStatus()
        // Something else can flip SleepDisabled back (seen 2026-10-27); re-apply instead of reporting forever.
        if setupNeeded || state == .unavailable("sleep is not disabled") || state == .unavailable("sleep is still disabled") {
            let trigger = "tick: \(String(describing: state)); re-applying"
            let write = reconcile(log: false)
            guard trigger + write != lastReapplyLog else { return }
            lastReapplyLog = trigger + write
            notice(trigger)
            notice(write)
        } else {
            lastReapplyLog = nil
        }
    }

    /// The command completes here, so AppKit can terminate immediately without a later reply.
    @discardableResult
    public func releaseForQuit(_ done: @escaping @MainActor @Sendable () -> Void) -> Bool {
        releaseBlocking()
        return false
    }

    public func releaseBlocking() {
        timer?.cancel()
        timer = nil
        wantsHold = false
        reconcile(restoring: enabled)
    }

    public func stop() {
        releaseBlocking()
    }

    /// Returns the write's log line; logs it unless a tick decides whether it repeats.
    @discardableResult
    private func reconcile(log: Bool = true, restoring: Bool = false) -> String {
        guard enabled else { return clearWhileOff(log: log, restoring: restoring) }
        let value = wantsHold ? "1" : "0"
        // shortcut: writing 0 also clears another app's 1; upgrade before supporting concurrent power apps.
        let message: String
        do {
            let result = try run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", value])
            if result.status == 0 {
                refreshStatus()
            } else {
                setState(.setupNeeded)
            }
            message = "write disablesleep \(value): sudo status \(result.status), readback \(String(describing: state))"
        } catch {
            setState(.setupNeeded)
            message = "write disablesleep \(value): sudo did not run, readback \(String(describing: state))"
        }
        // A failed write skipped the readback; only a readback of off proves sleep is back.
        if restoring, !wantsHold { checkRestored(state == .setupNeeded ? readback() : (lastReadOff ? .zero : nil)) }
        if log {
            lastReapplyLog = nil
            notice(message)
        }
        return message
    }

    /// Feature off (launch, disable, quit): the state is `.off` whatever sudo returns, and
    /// nothing is written when SleepDisabled already reads off (B52).
    private func clearWhileOff(log: Bool, restoring: Bool) -> String {
        setState(.off)
        if let value = readback(), value.isOff { return "disablesleep already 0 (protection off)" }
        let message: String
        do {
            let result = try run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"])
            message = "write disablesleep 0 (protection off): sudo status \(result.status)"
        } catch {
            message = "write disablesleep 0 (protection off): sudo did not run"
        }
        if restoring { checkRestored(readback()) }
        if log {
            lastReapplyLog = nil
            notice(message)
        }
        return message
    }

    private func readback() -> SettingValue? {
        guard let result = try? run("/usr/bin/pmset", ["-g"]),
              case .value(let value) = PmsetReadback.parse(stdout: result.output, exitStatus: result.status, truncated: false)
        else { lastReadOff = false; return nil }
        lastReadOff = value.isOff
        if value.isOff, restoreFailed { restoreFailed = false }
        return value
    }

    /// One warning per episode: it stays set across retries until a readback of off.
    private func checkRestored(_ value: SettingValue?) {
        guard value?.isOff != true, !restoreFailed else { return }
        restoreFailed = true
        notice("restore failed: sleep may still be disabled")
    }

    private func setState(_ newState: ClosedLidState) {
        guard newState != state else { return }
        state = newState
        closedLidLog.info("state \(String(describing: newState), privacy: .public)")
    }

    private func refreshStatus() {
        guard let value = readback() else {
            setState(.unavailable("could not read SleepDisabled"))
            return
        }
        if wantsHold {
            setState(value == .one ? .active : .unavailable("sleep is not disabled"))
        } else {
            setState(value.isOff ? .inactive : .unavailable("sleep is still disabled"))
        }
    }
}
