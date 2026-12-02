import Foundation
import SwiftUI
import Testing
@testable import Vigil
import VigilCLICore

@Suite("Release audit presentation fixes (N1–N9)")
@MainActor
struct ReleaseAuditPresentationTests {
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: ContinuousClock.Instant = .now
        func now() -> ContinuousClock.Instant { lock.withLock { current } }
        func advance(_ seconds: Int) { lock.withLock { current = current.advanced(by: .seconds(seconds)) } }
    }

    private func agyBucket(
        _ id: String = "gemini-5h",
        used: Double? = 25,
        raw: String = "5h",
        group: String = "",
        at date: Date? = nil
    ) -> AntigravityBucket {
        let observed = date ?? baseDate
        let reset = raw == "weekly" ? observed.addingTimeInterval(3 * 86_400) : observed.addingTimeInterval(3_600)
        return AntigravityBucket(
            id: id, name: id, group: group, description: "", rawWindow: raw,
            usedPercent: used, resetsAt: reset, observedAt: observed
        )
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - N1

    @Test("N1: omitted Argon selection drops from final menu-bar presentation and returns when reported again")
    func n1OmittedArgonSelectionDropsFromPresentationAndReturns() async {
        final class Queue: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [AntigravityUsageReading]
            init(_ items: [AntigravityUsageReading]) { self.items = items }
            func next() -> AntigravityUsageReading {
                lock.withLock { items.count > 1 ? items.removeFirst() : items[0] }
            }
        }

        let t1 = baseDate
        let t2 = baseDate.addingTimeInterval(300)
        let t3 = baseDate.addingTimeInterval(600)
        let queue = Queue([
            .init(buckets: [agyBucket("gemini-5h", used: 20, raw: "5h", at: t1), agyBucket("gemini-argon-wtu-weekly", used: 45, raw: "weekly", at: t1)], receivedAt: t1),
            .init(buckets: [agyBucket("gemini-5h", used: 22, raw: "5h", at: t2)], receivedAt: t2),
            .init(buckets: [agyBucket("gemini-5h", used: 24, raw: "5h", at: t3), agyBucket("gemini-argon-wtu-weekly", used: 50, raw: "weekly", at: t3)], receivedAt: t3),
        ])
        let clock = FakeClock()
        let fixture = ClarityFixture(); defer { fixture.stop() }
        let agyStore = AntigravityUsageStore(clock: clock.now, wallClock: { t1 }, probe: { queue.next() })
        let settings = SettingsStore(storage: ClarityStorage.upgraded(), threadStore: fixture.threads, codexStore: fixture.codex, claudeStore: fixture.claude, antigravityStore: agyStore)
        defer { agyStore.stop() }

        let argonLimit = MenuBarLimit(.antigravity, .window(.bucket("gemini-argon-wtu-weekly")))
        let geminiLimit = MenuBarLimit(.antigravity, .window(.bucket("gemini-5h")))
        settings.menuBarMode = .usage
        settings.menuBarShowUsage = .always
        settings.antigravityEnabled = true
        settings.menuBarLimits = [geminiLimit: nil, argonLimit: .atLeast75]

        agyStore.start(scheduleTimer: false)
        await waitUntil { !agyStore.row.isRefreshing && agyStore.row.snapshot?.receivedAt == t1 }

        // 1. Reported: Argon is included in effective preferences with its saved rule.
        #expect(settings.menuBarPreferences.limits[argonLimit] == .some(.atLeast75))

        // 2. Fresh read omits Argon: saved selection and rule stay in settings, but no "!" slot or "not reported" line appears.
        clock.advance(20)
        #expect(agyStore.requestRefresh())
        await waitUntil { !agyStore.row.isRefreshing && agyStore.row.snapshot?.receivedAt == t2 }
        #expect(settings.menuBarLimits[argonLimit] == .some(.atLeast75))
        let omittedInput = MenuBarInputAdapter.input(threads: fixture.threads, codex: fixture.codex, claude: fixture.claude, settings: settings, now: t2)
        let omittedPresentation = MenuBarReadoutFormatter.resolve(omittedInput)
        #expect(!omittedPresentation.slots.contains { $0.identity == .window(.antigravity, .bucket("gemini-argon-wtu-weekly")) })
        #expect(!omittedPresentation.tooltip.contains("Argon"))

        // 3. Reported again: Argon returns with its saved rule intact.
        clock.advance(20)
        #expect(agyStore.requestRefresh())
        await waitUntil { !agyStore.row.isRefreshing && agyStore.row.snapshot?.receivedAt == t3 }
        #expect(settings.menuBarPreferences.limits[argonLimit] == .some(.atLeast75))
        settings.setRule(.always, for: argonLimit)
        let returnedInput = MenuBarInputAdapter.input(threads: fixture.threads, codex: fixture.codex, claude: fixture.claude, settings: settings, now: t3)
        let returnedPresentation = MenuBarReadoutFormatter.resolve(returnedInput)
        let argonSlot = returnedPresentation.slots.first { $0.identity == .window(.antigravity, .bucket("gemini-argon-wtu-weekly")) }
        #expect(argonSlot?.valueText == "50%")
    }

    // MARK: - N3

    @Test("N3: cooldown message takes precedence over paused Antigravity in UsageRefresh.disabledReason")
    func n3CooldownPrecedesAntigravityPaused() async {
        let clock = FakeClock()
        let t = baseDate
        let codex = CodexUsageStore(
            clock: clock.now, wallClock: { t },
            probe: { _ in
                CodexUsageSnapshot(
                    limitID: "codex",
                    fiveHour: UsageWindow(durationMinutes: 300, usedPercent: 10, resetsAt: t.addingTimeInterval(3_600), observedAt: t),
                    weekly: nil, receivedAt: t
                )
            },
            homeCheck: { $0 == .codex }
        )
        let claude = ClaudeUsageStore(
            clock: clock.now, wallClock: { t },
            probe: { throw ClaudeUsageError.cancelled },
            setupCheck: { .init(configExists: false, executableExists: false) }
        )
        let agy = AntigravityUsageStore(
            clock: clock.now, wallClock: { t },
            probe: { throw AntigravityUsageError.unexpectedActivity },
            setupCheck: { .init(executableExists: true) }
        )
        defer { codex.stop(); claude.stop(); agy.stop() }

        codex.setEnabled(true, for: .codex)
        codex.setEnabled(false, for: .codex2)
        codex.start(scheduleTimer: false)
        agy.setEnabled(true)
        agy.start(scheduleTimer: false)

        await waitUntil { !codex.isRefreshingAny && !agy.row.isRefreshing && agy.isPausedAfterActivity }
        #expect(agy.isPausedAfterActivity)
        #expect(codex.cooldownRemaining(.codex) != nil)

        // Codex is in its 15 s cooldown, so Refresh should report the cooldown, not Antigravity paused.
        let reason = UsageRefresh.disabledReason(codex: codex, claude: [claude], antigravity: agy)
        #expect(reason == "Ready in 15s")
    }

    // MARK: - N9

    @Test("Devin keeps unified Refresh available through another provider’s cooldown")
    func devinRefreshDuringCodexCooldown() async {
        let clock = FakeClock()
        let t = baseDate
        let codex = CodexUsageStore(
            clock: clock.now, wallClock: { t },
            probe: { _ in throw CodexUsageError.cancelled },
            homeCheck: { _ in true }
        )
        let claude = ClaudeUsageStore(
            clock: clock.now, wallClock: { t },
            probe: { throw ClaudeUsageError.cancelled },
            setupCheck: { .init(configExists: false, executableExists: false) }
        )
        let agy = AntigravityUsageStore(
            clock: clock.now, wallClock: { t },
            probe: { throw AntigravityUsageError.cancelled },
            setupCheck: { .init(executableExists: false) }
        )
        let devin = DevinUsageStore(clock: clock.now, wallClock: { t }, read: { _ in .notSetUp })
        defer { codex.stop(); claude.stop(); agy.stop(); devin.stop() }

        codex.setEnabled(false, for: .codex)
        codex.setEnabled(false, for: .codex2)
        claude.setEnabled(false)
        agy.setEnabled(false)
        devin.setEnabled(true)

        devin.start(scheduleTimer: false)
        await waitUntil { devin.setup.folderExists == false }

        codex.setEnabled(true, for: .codex)
        codex.start(scheduleTimer: false)
        await waitUntil { !codex.isRefreshingAny }
        #expect(codex.cooldownRemaining(.codex) == 15)
        #expect(UsageRefresh.disabledReason(codex: codex, claude: [claude], antigravity: agy) == "Ready in 15s")
        #expect(UsageRefresh.canRefresh(codex: codex, claude: [claude], antigravity: agy, devin: devin))
        #expect(UsageRefresh.refreshIfAllowed(codex: codex, claude: [claude], antigravity: agy, devin: devin))
        #expect(!codex.isRefreshingAny && devin.row.isRefreshing)
        #expect(UsageRefresh.disabledReason(codex: codex, claude: [claude], antigravity: agy, devin: devin) == "Refreshing")
    }

    // MARK: - N5

    @Test("N5: empty Devin cache does not show reading ellipsis after read completes")
    func n5EmptyDevinCacheDoesNotShowReading() async {
        let clock = FakeClock()
        let t = baseDate
        let devin = DevinUsageStore(clock: clock.now, wallClock: { t }, read: { _ in .noReading })
        defer { devin.stop() }
        devin.setEnabled(true)
        devin.start(scheduleTimer: false)
        await waitUntil { !devin.row.isRefreshing && devin.row.noReading }

        let account = MenuBarInputAdapter.account(devin, nickname: nil, now: t)
        for limit in [MenuBarLimit(.devin, .window(.weekly)), MenuBarLimit(.devin, .highest)] {
            let input = MenuBarInput(
                aggregate: .idle,
                counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
                codex: MenuBarAccountInput(account: .codex, availability: .notSetUp),
                codex2: MenuBarAccountInput(account: .codex2, availability: .notSetUp),
                claude: MenuBarAccountInput(account: .claude, availability: .notSetUp),
                devin: account,
                preferences: MenuBarPreferences(mode: .usage, limits: [limit: nil], showUsage: .always),
                now: t
            )
            let p = MenuBarReadoutFormatter.resolve(input)
            #expect(p.slots.isEmpty, Comment(rawValue: "Unexpected slots for \(limit.rawValue): \(p.slots)"))
            #expect(!p.tooltip.contains("reading"), Comment(rawValue: p.tooltip))
            #expect(p.tooltip.contains("Devin · no usage yet"), Comment(rawValue: p.tooltip))
        }
    }

    // MARK: - N6

    @Test("N6: spent Devin tooltip keeps reset reason and age when Devin is not drawn in the bar")
    func n6SpentDevinTooltipOffBarShowsReasonAndAge() {
        let t = baseDate
        let devin = MenuBarAccountInput(
            account: .devin,
            accountStale: true,
            age: 2 * 3_600,
            receivedAt: t.addingTimeInterval(-2 * 3_600),
            windows: [],
            missingWindowReason: "weekly reset since last reading"
        )
        let codex = MenuBarAccountInput(
            account: .codex,
            receivedAt: t,
            windows: [MenuBarWindowInput(kind: .fiveHour, window: UsageWindow(durationMinutes: 300, usedPercent: 10, resetsAt: t.addingTimeInterval(3_600), observedAt: t))]
        )
        let cases: [(MenuBarMode, [MenuBarLimit: MenuBarShowUsage?])] = [
            (.status, [.init(.devin, .window(.weekly)): nil]),
            (.usage, [.init(.codex, .window(.fiveHour)): nil]),
        ]
        for (mode, limits) in cases {
            let input = MenuBarInput(
                aggregate: .idle,
                counts: AttentionCounts(working: 0, waiting: 0, unknown: 0),
                codex: codex,
                codex2: MenuBarAccountInput(account: .codex2, availability: .notSetUp),
                claude: MenuBarAccountInput(account: .claude, availability: .notSetUp),
                devin: devin,
                preferences: MenuBarPreferences(mode: mode, limits: limits, showUsage: .always),
                now: t
            )
            let p = MenuBarReadoutFormatter.resolve(input)
            #expect(p.tooltip.contains("Devin · weekly reset since last reading · 2h ago"), Comment(rawValue: p.tooltip))
            #expect(!p.tooltip.contains("Devin · no usage reported · stale"), Comment(rawValue: p.tooltip))
        }
    }

    // MARK: - N2

    @Test("N2: marker toggles use reported Antigravity bucket duration, not bucket ID")
    func n2MarkerTogglesUseAntigravityBucketDuration() {
        let bucketLimit = MenuBarLimit(.antigravity, .window(.bucket("gemini-5h")))

        // Reported as 5-hour (300 min): 5-hour enabled, weekly disabled.
        let fiveHourBuckets = [agyBucket("gemini-5h", used: 30, raw: "5h")]
        #expect(MenuBarMarkersSection.canUseMarker(.fiveHour, limits: [bucketLimit], antigravityBuckets: fiveHourBuckets))
        #expect(!MenuBarMarkersSection.canUseMarker(.weekly, limits: [bucketLimit], antigravityBuckets: fiveHourBuckets))

        // Same ID reported as weekly (10,080 min): 5-hour disabled, weekly enabled (uses reported duration, not ID).
        let weeklyBuckets = [agyBucket("gemini-5h", used: 30, raw: "weekly")]
        #expect(!MenuBarMarkersSection.canUseMarker(.fiveHour, limits: [bucketLimit], antigravityBuckets: weeklyBuckets))
        #expect(MenuBarMarkersSection.canUseMarker(.weekly, limits: [bucketLimit], antigravityBuckets: weeklyBuckets))

        // Unknown duration or unread bucket: neither marker toggle can apply.
        let unknownBuckets = [agyBucket("gemini-5h", used: 30, raw: "monthly")]
        #expect(!MenuBarMarkersSection.canUseMarker(.fiveHour, limits: [bucketLimit], antigravityBuckets: unknownBuckets))
        #expect(!MenuBarMarkersSection.canUseMarker(.weekly, limits: [bucketLimit], antigravityBuckets: unknownBuckets))
        #expect(!MenuBarMarkersSection.canUseMarker(.fiveHour, limits: [bucketLimit], antigravityBuckets: []))
        #expect(!MenuBarMarkersSection.canUseMarker(.weekly, limits: [bucketLimit], antigravityBuckets: []))

        // Standard limits still match.
        #expect(MenuBarMarkersSection.canUseMarker(.fiveHour, limits: [.init(.codex, .window(.fiveHour))], antigravityBuckets: []))
        #expect(!MenuBarMarkersSection.canUseMarker(.weekly, limits: [.init(.codex, .window(.fiveHour))], antigravityBuckets: []))
        #expect(!MenuBarMarkersSection.canUseMarker(.fiveHour, limits: [.init(.devin, .window(.weekly))], antigravityBuckets: []))
        #expect(MenuBarMarkersSection.canUseMarker(.weekly, limits: [.init(.devin, .window(.weekly))], antigravityBuckets: []))
        #expect(MenuBarMarkersSection.canUseMarker(.fiveHour, limits: [.init(.antigravity, .highest)], antigravityBuckets: []))
        #expect(MenuBarMarkersSection.canUseMarker(.weekly, limits: [.init(.antigravity, .highest)], antigravityBuckets: []))
    }

    // MARK: - N4

    @Test("N4: Antigravity panel block shows reading age on failed refresh and when stale without a failure")
    func n4AntigravityStaleAgeOnFailureAndWithoutFailure() {
        // Failed refresh with a previous snapshot includes "Couldn't refresh" and the age.
        let withSnapshot = AntigravityAccountBlock.failureText(.timedOut, hasSnapshot: true, age: 3 * 3_600)
        #expect(withSnapshot == "Couldn’t refresh · Probe timed out · 3h ago")

        // Failed refresh without a snapshot keeps the bare failure message.
        let withoutSnapshot = AntigravityAccountBlock.failureText(.timedOut, hasSnapshot: false, age: nil)
        #expect(withoutSnapshot == "Probe timed out")

        // Stale without failure shows "Updated <age> ago"; fresh or cached returns nil.
        #expect(AntigravityAccountBlock.staleCaption(hasSnapshot: true, isCached: false, isAccountStale: true, age: 15 * 60) == "Updated 15m ago")
        #expect(AntigravityAccountBlock.staleCaption(hasSnapshot: true, isCached: false, isAccountStale: false, age: 60) == nil)
        #expect(AntigravityAccountBlock.staleCaption(hasSnapshot: true, isCached: true, isAccountStale: true, age: 15 * 60) == nil)
        #expect(AntigravityAccountBlock.staleCaption(hasSnapshot: false, isCached: false, isAccountStale: true, age: nil) == nil)
    }

    // MARK: - N7

    @Test("N7: rejected second-account folder shows its problem message while the account is off")
    func n7RejectedSecondAccountFolderShowsProblemWhileOff() {
        let codexOffProblem = SecondCodexAccountSection.status(
            enabled: false, problem: .outsideHome, folderExists: false,
            row: CodexUsageRow(account: .codex2), folderText: nil, age: nil
        )
        #expect(codexOffProblem?.text == AccountFolder.Problem.outsideHome.message)
        #expect(codexOffProblem?.warning == true)

        let codexOffClean = SecondCodexAccountSection.status(
            enabled: false, problem: nil, folderExists: false,
            row: CodexUsageRow(account: .codex2), folderText: nil, age: nil
        )
        #expect(codexOffClean == nil)

        let claudeOffProblem = SecondClaudeAccountSection.status(
            enabled: false, problem: .reserved, folderExists: false,
            row: ClaudeUsageRow(), isPaused: false, sameLogin: false, folderText: nil, age: nil
        )
        #expect(claudeOffProblem?.text == Claude2Folder.Problem.reserved.message)
        #expect(claudeOffProblem?.warning == true)

        let claudeOffClean = SecondClaudeAccountSection.status(
            enabled: false, problem: nil, folderExists: false,
            row: ClaudeUsageRow(), isPaused: false, sameLogin: false, folderText: nil, age: nil
        )
        #expect(claudeOffClean == nil)
    }
}
