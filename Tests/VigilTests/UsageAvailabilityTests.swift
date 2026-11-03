import Foundation
import Testing
@testable import Vigil

private final class AvailabilityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock().now
    func now() -> ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ seconds: Double) { lock.withLock { instant += .milliseconds(Int64(seconds * 1_000)) } }
}

private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func record(_ key: String) { lock.withLock { counts[key, default: 0] += 1 } }
    func count(_ key: String) -> Int { lock.withLock { counts[key, default: 0] } }
}

/// Mutable injected setup metadata, standing in for the real home and executable checks.
private final class SetupBox: @unchecked Sendable {
    private let lock = NSLock()
    private var homes: [CodexAccountID: Bool?] = [:]
    private var claude = ClaudeUsageStore.Setup()
    func setHome(_ account: CodexAccountID, _ exists: Bool?) { lock.withLock { homes[account] = .some(exists) } }
    func home(_ account: CodexAccountID) -> Bool? { lock.withLock { homes[account] ?? nil } }
    func setClaude(config: Bool?, executable: Bool?) {
        lock.withLock { claude = .init(configExists: config, executableExists: executable) }
    }
    func claudeSetup() -> ClaudeUsageStore.Setup { lock.withLock { claude } }
}

private func window(_ minutes: Int, _ percent: Double, observed: Date = Date()) -> UsageWindow {
    UsageWindow(durationMinutes: minutes, usedPercent: percent, resetsAt: observed.addingTimeInterval(3_600), observedAt: observed)
}

private func codexSnapshot(_ at: Date = Date()) -> CodexUsageSnapshot {
    CodexUsageSnapshot(limitID: "codex", fiveHour: window(300, 12, observed: at), weekly: window(10_080, 34, observed: at), receivedAt: at)
}

private func claudeReading(
    _ at: Date = Date(),
    legacy: [String: (displayName: String, report: ClaudeReportedWindow)] = [:]
) -> ClaudeUsageReading {
    ClaudeUsageReading(
        fiveHour: .value(window(300, 8, observed: at)), weekly: .value(window(10_080, 55, observed: at)),
        modelScoped: nil, legacyModels: legacy,
        account: ClaudeAccountInfo(email: "a@example.test"), subscriptionType: "max",
        receivedAt: at, claudeVersion: "2.1.200"
    )
}

@Suite("Usage setup classification")
struct UsageAvailabilityClassifierTests {
    @Test("Codex: absent home with no evidence is not set up; unknown metadata stays visible")
    func codexMatrix() {
        let empty = CodexUsageRow(account: .codex2)
        #expect(UsageAvailability.codex(empty, homeExists: false) == .notSetUp)
        #expect(UsageAvailability.codex(empty, homeExists: nil) == .checking)
        #expect(UsageAvailability.codex(empty, homeExists: true) == .present)

        var noExecutable = empty
        noExecutable.apply(error: .executableUnavailable)
        #expect(UsageAvailability.codex(noExecutable, homeExists: true) == .present)
        #expect(UsageAvailability.codex(noExecutable, homeExists: false) == .notSetUp)

        var missingHome = empty
        missingHome.apply(error: .accountHomeMissing)
        #expect(UsageAvailability.codex(missingHome, homeExists: false) == .notSetUp)

        for failure in [CodexUsageError.loginRequired, .timedOut, .protocolFailure, .wrongHome, .invalidLimits] {
            var failing = empty
            failing.apply(error: failure)
            #expect(UsageAvailability.codex(failing, homeExists: false) == .present, "\(failure)")
        }

        var prior = empty
        prior.apply(codexSnapshot())
        prior.apply(error: .accountHomeMissing)
        #expect(prior.snapshot != nil)
        #expect(UsageAvailability.codex(prior, homeExists: false) == .present)
    }

    @Test("Claude: hidden only when config and executable are both absent with no evidence")
    func claudeMatrix() {
        let empty = ClaudeUsageRow()
        #expect(UsageAvailability.claude(empty, isPaused: false, configExists: false, executableExists: false) == .notSetUp)
        #expect(UsageAvailability.claude(empty, isPaused: false, configExists: true, executableExists: false) == .present)
        #expect(UsageAvailability.claude(empty, isPaused: false, configExists: false, executableExists: true) == .present)
        #expect(UsageAvailability.claude(empty, isPaused: false, configExists: nil, executableExists: false) == .checking)
        #expect(UsageAvailability.claude(empty, isPaused: true, configExists: false, executableExists: false) == .present)

        var noExecutable = empty
        noExecutable.apply(error: .executableUnavailable)
        #expect(UsageAvailability.claude(noExecutable, isPaused: false, configExists: true, executableExists: false) == .present)
        #expect(UsageAvailability.claude(noExecutable, isPaused: false, configExists: false, executableExists: false) == .notSetUp)

        for failure in [ClaudeUsageError.loginRequired, .timedOut, .methodUnavailable, .isolationUnavailable, .claudeTooOld] {
            var failing = empty
            failing.apply(error: failure)
            #expect(UsageAvailability.claude(failing, isPaused: false, configExists: false, executableExists: false) == .present, "\(failure)")
        }

        var prior = empty
        prior.apply(claudeReading())
        #expect(UsageAvailability.claude(prior, isPaused: false, configExists: false, executableExists: false) == .present)
    }

    @Test("Second Claude account: off is never shown; a missing folder hides it without evidence")
    func claude2Availability() {
        let empty = ClaudeUsageRow()
        var prior = empty
        prior.apply(claudeReading())
        for row in [empty, prior] {
            #expect(UsageAvailability.claude2(row, isPaused: true, enabled: false, folderExists: true) == .notSetUp)
        }
        #expect(UsageAvailability.claude2(empty, isPaused: false, enabled: true, folderExists: true) == .present)
        #expect(UsageAvailability.claude2(empty, isPaused: false, enabled: true, folderExists: false) == .notSetUp)
        #expect(UsageAvailability.claude2(empty, isPaused: false, enabled: true, folderExists: nil) == .checking)
        #expect(UsageAvailability.claude2(prior, isPaused: false, enabled: true, folderExists: false) == .present)
        var missing = empty
        missing.apply(error: .configFolderMissing)
        #expect(UsageAvailability.claude2(missing, isPaused: false, enabled: true, folderExists: false) == .notSetUp)
        var login = empty
        login.apply(error: .loginRequired)
        #expect(UsageAvailability.claude2(login, isPaused: false, enabled: true, folderExists: false) == .present)
    }
}

@MainActor
@Suite("Usage setup scheduling guards")
struct UsageAvailabilityStoreTests {
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func codexStore(_ clock: AvailabilityClock, _ log: ProbeLog, _ setup: SetupBox) -> CodexUsageStore {
        CodexUsageStore(
            clock: clock.now, wallClock: Date.init,
            probe: { account in log.record(account.rawValue); return codexSnapshot() },
            homeCheck: { setup.home($0) }
        )
    }

    private func claudeStore(_ clock: AvailabilityClock, _ log: ProbeLog, _ setup: SetupBox) -> ClaudeUsageStore {
        ClaudeUsageStore(
            clock: clock.now,
            probe: { log.record("claude"); return claudeReading() },
            setupCheck: { setup.claudeSetup() }
        )
    }

    @Test("Codex-only: an absent codex2 home is skipped and discovered once it appears")
    func codexOnlyAndLaterAppearance() async {
        let clock = AvailabilityClock()
        let log = ProbeLog()
        let setup = SetupBox()
        setup.setHome(.codex, true)
        setup.setHome(.codex2, false)
        let store = codexStore(clock, log, setup)
        store.start(scheduleTimer: false)
        await settle()
        #expect(log.count("codex") == 1)
        #expect(log.count("codex2") == 0)
        #expect(store.availability(.codex) == .present)
        #expect(store.availability(.codex2) == .notSetUp)
        #expect(!store.canRefresh(.codex2))

        clock.advance(15)
        #expect(store.refresh(account: .codex2) == false)
        #expect(log.count("codex2") == 0)

        // Set up later: the next explicit refresh rechecks metadata and probes it.
        setup.setHome(.codex2, true)
        #expect(store.refresh(account: .codex2))
        await settle()
        #expect(log.count("codex2") == 1)
        #expect(store.availability(.codex2) == .present)
        store.stop()
    }

    @Test("A not-set-up account is rechecked at the automatic cadence, not every tick")
    func automaticRecheckCadence() async {
        let clock = AvailabilityClock()
        let log = ProbeLog()
        let setup = SetupBox()
        setup.setHome(.codex, false)
        setup.setHome(.codex2, false)
        let store = codexStore(clock, log, setup)
        store.start(scheduleTimer: false)
        await settle()
        setup.setHome(.codex, true)
        clock.advance(60)
        store.handleWake()
        await settle()
        #expect(log.count("codex") == 0)
        clock.advance(240)
        store.handleWake()
        await settle()
        #expect(log.count("codex") == 1)
        #expect(log.count("codex2") == 0)
        store.stop()
    }

    @Test("Claude-only and both missing: absent sources are never probed; Check Again finds a new one")
    func claudeOnlyAndBothMissing() async {
        let clock = AvailabilityClock()
        let log = ProbeLog()
        let setup = SetupBox()
        setup.setHome(.codex, false)
        setup.setHome(.codex2, false)
        setup.setClaude(config: false, executable: false)
        let codex = codexStore(clock, log, setup)
        let claude = claudeStore(clock, log, setup)
        codex.start(scheduleTimer: false)
        claude.start(scheduleTimer: false)
        await settle()
        #expect(log.count("claude") == 0)
        #expect(claude.availability == .notSetUp)
        #expect(!UsageRefresh.hasVisibleSource(codex: codex, claude: claude))
        #expect(!UsageRefresh.canRefresh(codex: codex, claude: claude))
        #expect(UsageRefresh.checkAgain(codex: codex, claude: claude) == false)
        await settle()
        #expect(log.count("codex") + log.count("codex2") + log.count("claude") == 0)

        setup.setClaude(config: true, executable: true)
        #expect(UsageRefresh.checkAgain(codex: codex, claude: claude))
        await settle()
        #expect(log.count("claude") == 1)
        #expect(claude.availability == .present)
        #expect(UsageRefresh.hasVisibleSource(codex: codex, claude: claude))
        #expect(codex.availability(.codex) == .notSetUp)
        codex.stop()
        claude.stop()
    }

    @Test("A configured account whose executable is missing stays visible with its error")
    func configuredButFailing() async {
        let clock = AvailabilityClock()
        let setup = SetupBox()
        setup.setHome(.codex, true)
        setup.setHome(.codex2, false)
        setup.setClaude(config: true, executable: false)
        let codex = CodexUsageStore(
            clock: clock.now, wallClock: Date.init,
            probe: { _ in throw CodexUsageError.executableUnavailable },
            homeCheck: { setup.home($0) }
        )
        let claude = ClaudeUsageStore(
            clock: clock.now, probe: { throw ClaudeUsageError.executableUnavailable },
            setupCheck: { setup.claudeSetup() }
        )
        codex.start(scheduleTimer: false)
        claude.start(scheduleTimer: false)
        await settle()
        #expect(codex.row(for: .codex).failure == .executableUnavailable)
        #expect(codex.availability(.codex) == .present)
        #expect(claude.row.failure == .executableUnavailable)
        #expect(claude.availability == .present)
        codex.stop()
        claude.stop()
    }

    @Test("Refresh and Retry become eligible exactly at the 15 s boundary; paused Claude stays isolated")
    func cooldownBoundary() async {
        let clock = AvailabilityClock()
        let log = ProbeLog()
        let codex = CodexUsageStore(clock: clock.now, wallClock: Date.init, probe: { account in
            log.record(account.rawValue); return codexSnapshot()
        })
        let claude = ClaudeUsageStore(clock: clock.now, probe: {
            log.record("claude")
            throw ClaudeUsageError.unexpectedActivity
        })
        codex.start(scheduleTimer: false)
        claude.start(scheduleTimer: false)
        await settle()
        #expect(claude.isPausedAfterActivity)

        clock.advance(14.9)
        #expect(!UsageRefresh.canRefresh(codex: codex, claude: claude))
        #expect(UsageRefresh.disabledReason(codex: codex, claude: claude) == "Ready in 1s")
        #expect(!claude.canRefresh)
        #expect((codex.cooldownRemaining(.codex) ?? 0) > 0)
        #expect((claude.cooldownRemaining ?? 0) > 0)

        clock.advance(0.1)
        #expect(UsageRefresh.canRefresh(codex: codex, claude: claude))
        #expect(UsageRefresh.disabledReason(codex: codex, claude: claude) == nil)
        #expect(codex.cooldownRemaining(.codex) == nil)
        #expect(claude.canRefresh)
        #expect(!claude.canRequestRefresh)

        // The unified control refreshes Codex but never unblocks the paused Claude row.
        #expect(UsageRefresh.userInitiated(codex: codex, claude: claude))
        await settle()
        #expect(log.count("claude") == 1)
        #expect(claude.isPausedAfterActivity)
        codex.stop()
        claude.stop()
    }
}

@Suite("Claude model rows")
struct ClaudeModelRowTests {
    @Test("Model setting across reported, empty, retained and explicitly cleared windows")
    func modelSettingMatrix() {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let later = first.addingTimeInterval(600)
        var row = ClaudeUsageRow()
        row.apply(claudeReading(first, legacy: ["opus": ("Opus", .value(window(10_080, 64, observed: first)))]))
        let reported = row.snapshot?.models ?? []
        #expect(reported.count == 1)
        #expect(ClaudeModelLimitsPresentation.resolve(.automatic, models: reported) == .fullBars(reported))
        #expect(ClaudeModelLimitsPresentation.resolve(.textOnly, models: reported) == .textOnly(count: 1))
        #expect(ClaudeModelLimitsPresentation.resolve(.hidden, models: reported) == .hidden)

        // Absent on the next read: retained, still shown, and marked by its older observation.
        row.apply(claudeReading(later))
        let retained = row.snapshot?.models ?? []
        #expect(retained.count == 1)
        #expect(retained.first.map { $0.window.observedAt < later } == true)
        #expect(ClaudeModelLimitsPresentation.resolve(.fullBars, models: retained) == .fullBars(retained))

        // A whole-account failure keeps them.
        row.apply(error: .timedOut)
        #expect(row.snapshot?.models.count == 1)

        // Explicitly not reported: cleared, so every setting hides model content.
        row.apply(claudeReading(later.addingTimeInterval(600), legacy: ["opus": ("Opus", .notReported)]))
        let cleared = row.snapshot?.models ?? []
        #expect(cleared.isEmpty)
        for setting in ClaudeModelLimitsSetting.allCases {
            #expect(ClaudeModelLimitsPresentation.resolve(setting, models: cleared) == .hidden)
        }
    }
}
