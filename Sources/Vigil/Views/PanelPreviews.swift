#if DEBUG
import SwiftUI
import AppKit

/// Fixture stores for Xcode previews of the actual `PanelView`. Nothing here reads T3,
/// credentials, account homes, battery state or power assertions: usage rows are seeded
/// synchronously from canned readings and setup metadata is injected.
@MainActor
enum PreviewFixtures {
    nonisolated static func window(_ minutes: Int, _ percent: Double, resetsIn seconds: TimeInterval, observed: Date = Date()) -> UsageWindow {
        UsageWindow(durationMinutes: minutes, usedPercent: percent, resetsAt: Date().addingTimeInterval(seconds), observedAt: observed)
    }

    // MARK: Threads and power

    enum Power { case normal, assertionFailure, lowBattery }

    static func threadStore(
        _ threads: [ThreadSummary],
        health: ReadHealth? = nil,
        readProblem: T3ReadProblem? = nil,
        manual: Bool = false,
        power: Power = .normal
    ) -> ThreadStore {
        let failing = power == .assertionFailure
        let store = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-preview"),
            powerAssertion: PowerAssertionController(operations: .init(
                create: { _ in (failing ? -536_870_212 : 0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 }
            )),
            batteryMonitor: BatteryMonitor(reader: { power == .lowBattery ? BatteryReading(percent: 24, isOnBatteryPower: true) : nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
        )
        store.hold = manual ? .untilDismissed : .automatic
        store.batteryMonitor.refresh()
        store.seedForPreview(threads: threads, health: health ?? .ok(at: Date()), readProblem: readProblem)
        if failing { store.powerAssertion.hold(named: "Vigil — preview") }
        return store
    }

    static func thread(
        _ id: String, _ title: String, _ state: ThreadState, minutes: Double,
        project: String = "vigil", runtime: String? = "running", input: Bool = false,
        parent: String? = nil, runningAgents: Int = 0
    ) -> ThreadSummary {
        let since = Date().addingTimeInterval(-minutes * 60)
        let waiting = state == .waiting
        return ThreadSummary(
            threadId: id, title: title, projectId: project, projectTitle: project,
            updatedAt: since, snoozedUntil: nil, isMuted: false,
            pendingApprovalCount: waiting && !input ? 1 : 0, pendingUserInputCount: waiting && input ? 1 : 0,
            hasActionableProposedPlan: false, hasRunning: state == .working,
            runningSince: state == .working ? since : nil, hasUnknownTurnState: { if case .unknown = state { return true }; return false }(),
            state: state, observedStateSince: since,
            runtimeStatus: state == .working ? runtime : nil,
            parentThreadId: parent, runningSubagentCount: runningAgents
        )
    }

    /// The approved mockup's five rows: two waiting, confirmed and unconfirmed work, one unknown.
    static let mockupThreads = [
        thread("1", "Approve migration for usage cadence settings", .waiting, minutes: 3),
        thread("2", "Answer the plan question about export", .waiting, minutes: 12, project: "t3-tools", input: true),
        thread("3", "Polish the 1.0 panel layout", .working, minutes: 14),
        thread("4", "Investigate outside-click dismissal on macOS 27 with a very long title", .working, minutes: 72, runtime: nil),
        thread("5", "Refactor skill loader", .unknown(reason: "unrecognised turn state: paused"), minutes: 5, project: "agent-instructions"),
    ]

    static let workingThreads = [
        thread("3", "Polish the 1.0 panel layout", .working, minutes: 14),
        thread("6", "Write the 1.0c menu plan", .working, minutes: 3),
    ]

    /// B50: a parent waiting on two working agents and one done, next to a parent whose agent asks.
    static let nestedThreads = [
        thread("10", "Ship thread nesting", .idle, minutes: 20, runningAgents: 2),
        thread("11", "Build the reader columns", .working, minutes: 9, parent: "10"),
        thread("12", "Workflow · test the grouping", .working, minutes: 4, parent: "10"),
        thread("13", "Plan the panel rows", .idle, minutes: 15, parent: "10"),
        thread("14", "Review the settings copy", .idle, minutes: 30),
        thread("15", "Check the native rows", .waiting, minutes: 2, parent: "14"),
        thread("3", "Polish the 1.0 panel layout", .working, minutes: 14),
    ]

    static let manyThreads = mockupThreads + (6...9).map {
        thread("\($0)", "Background task number \($0) with a title long enough to truncate in the row", .working, minutes: Double($0))
    }

    // MARK: Codex

    enum CodexScenario { case mockup, codexOnly, none, failedRetained, loginRequired, executableMissing, oneWindow }

    nonisolated static func codexSnapshot(_ account: CodexAccountID, at now: Date = Date()) -> CodexUsageSnapshot {
        if account == .codex {
            return CodexUsageSnapshot(limitID: "codex",
                fiveHour: window(300, 42, resetsIn: 2 * 3_600 + 13 * 60, observed: now),
                weekly: window(10_080, 72, resetsIn: 4 * 86_400, observed: now),
                accountID: "a", receivedAt: now)
        }
        // The 5 h window is retained from a reading 12 minutes older than the snapshot.
        return CodexUsageSnapshot(limitID: "codex",
            fiveHour: window(300, 63, resetsIn: 46 * 60, observed: now.addingTimeInterval(-12 * 60)),
            weekly: window(10_080, 18, resetsIn: 5 * 86_400 + 3_600, observed: now),
            accountID: "b", receivedAt: now)
    }

    static func codexStore(_ scenario: CodexScenario) -> CodexUsageStore {
        let homes: [CodexAccountID: Bool] = switch scenario {
        case .none: [.codex: false, .codex2: false]
        case .codexOnly: [.codex: true, .codex2: false]
        default: [.codex: true, .codex2: true]
        }
        let clock = ContinuousClock()
        let store = CodexUsageStore(
            clock: { clock.now }, wallClock: Date.init,
            probe: { codexSnapshot($0) },
            homeCheck: { homes[$0] }
        )
        store.seedForPreview(.codex, snapshot: homes[.codex] == true ? codexSnapshot(.codex) : nil)
        switch scenario {
        case .failedRetained:
            let old = Date().addingTimeInterval(-14 * 60)
            store.seedForPreview(.codex2, snapshot: codexSnapshot(.codex2, at: old), failure: .timedOut, age: 14 * 60)
        case .loginRequired:
            store.seedForPreview(.codex2, snapshot: nil, failure: .loginRequired)
        case .executableMissing:
            store.seedForPreview(.codex2, snapshot: nil, failure: .executableUnavailable)
        case .oneWindow:
            let now = Date()
            store.seedForPreview(.codex2, snapshot: CodexUsageSnapshot(limitID: "codex", fiveHour: nil,
                weekly: window(10_080, 90, resetsIn: 2 * 86_400, observed: now), accountID: "b", receivedAt: now))
        default:
            store.seedForPreview(.codex2, snapshot: homes[.codex2] == true ? codexSnapshot(.codex2) : nil)
        }
        return store
    }

    // MARK: Claude

    enum ClaudeScenario { case withModels, noModels, paused, notSetUp, staleOnly, failedRetained, loginRequired }

    nonisolated static func claudeReading(models: Bool = true, at now: Date = Date()) -> ClaudeUsageReading {
        let windows: [ClaudeModelWindow] = models ? [
            ClaudeModelWindow(id: "opus", displayName: "Opus", window: window(10_080, 64, resetsIn: 5 * 86_400, observed: now)),
            ClaudeModelWindow(id: "sonnet", displayName: "Sonnet", window: window(10_080, 12, resetsIn: 5 * 86_400, observed: now)),
        ] : []
        return ClaudeUsageReading(
            fiveHour: .value(window(300, 8, resetsIn: 3 * 3_600 + 59 * 60, observed: now)),
            weekly: .value(window(10_080, 55, resetsIn: 5 * 86_400, observed: now)),
            modelScoped: windows, legacyModels: [:],
            account: ClaudeAccountInfo(email: "preview@example.com", subscriptionType: "max"),
            subscriptionType: "max", receivedAt: now, claudeVersion: "2.1.200"
        )
    }

    static func claudeStore(_ scenario: ClaudeScenario) -> ClaudeUsageStore {
        let setup = scenario == .notSetUp
            ? ClaudeUsageStore.Setup(configExists: false, executableExists: false)
            : ClaudeUsageStore.Setup(configExists: true, executableExists: true)
        let clock = ContinuousClock()
        let store = ClaudeUsageStore(
            clock: { clock.now },
            probe: { claudeReading() },
            setupCheck: { setup }
        )
        switch scenario {
        case .withModels: store.seedForPreview(claudeReading())
        case .noModels: store.seedForPreview(claudeReading(models: false))
        case .paused: store.seedForPreview(claudeReading(), paused: true)
        case .notSetUp: store.seedForPreview(nil)
        case .staleOnly:
            store.seedForPreview(claudeReading(at: Date().addingTimeInterval(-12 * 60)), age: 12 * 60)
        case .failedRetained:
            store.seedForPreview(claudeReading(at: Date().addingTimeInterval(-9 * 60)), failure: .timedOut, age: 9 * 60)
        case .loginRequired: store.seedForPreview(nil, failure: .loginRequired)
        }
        return store
    }

    final class MemoryStorage: SettingsStorage {
        static func upgraded() -> MemoryStorage {
            let storage = MemoryStorage()
            storage.values["pollInterval"] = 2.0
            return storage
        }
        private var values: [String: Any] = [:]
        func object(forKey key: String) -> Any? { values[key] }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
    }

    /// Builds the actual panel with settings in memory, never in the real defaults domain.
    static func panel(
        _ threads: ThreadStore, _ codex: CodexUsageStore, _ claude: ClaudeUsageStore,
        models: ClaudeModelLimitsSetting = .automatic, expanded: Bool = false, maxHeight: CGFloat = 1_000,
        nicknames: [AccountRef: String] = [:], expandedGroups: Set<String> = []
    ) -> PanelView {
        let settings = SettingsStore(storage: MemoryStorage.upgraded(), threadStore: threads, codexStore: codex, claudeStore: claude)
        for (account, nickname) in nicknames { settings.setNickname(nickname, for: account) }
        return PanelView(
            store: threads, usageStore: codex, claudeUsageStore: claude,
            settings: settings, maxHeight: maxHeight, startsExpanded: expanded, expandedGroups: expandedGroups,
            modelLimits: models
        )
    }

    /// The mockup fixture. Its default cap is taller than production's so the whole panel can be
    /// compared; pass 720 to see today's cap and scrolling.
    static func mockup(expanded: Bool, maxHeight: CGFloat = 1_000) -> PanelView {
        panel(threadStore(mockupThreads), codexStore(.mockup), claudeStore(.withModels), expanded: expanded, maxHeight: maxHeight)
    }
}

/// The real popover material behind a preview panel (production uses NSPopover's own).
private struct PreviewPopoverMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Lays out labelled panels side by side on the popover material, like the approved boards.
private struct PanelBoard: View {
    let title: String
    let items: [(String, AnyView)]
    var dark = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.weight(.semibold))
            HStack(alignment: .top, spacing: 24) {
                ForEach(items.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(items[index].0).font(.headline).foregroundStyle(.secondary)
                        items[index].1
                            .background(PreviewPopoverMaterial())
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
                            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    }
                }
            }
        }
        .padding(28)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
        .environment(\.colorScheme, dark ? .dark : .light)
    }
}

private typealias F = PreviewFixtures

// `PreviewProvider` rather than `#Preview`: the Command Line Tools toolchain used by
// `swift build` lacks the PreviewsMacros plugin.

/// 0 · The approved mockup, expanded, light and dark (compare with img/1-0-main-ui-final.png).
struct PanelMockupExpanded_Previews: PreviewProvider {
    static var previews: some View {
        HStack(alignment: .top, spacing: 0) {
            PanelBoard(title: "Light · expanded", items: [("Actual PanelView", AnyView(F.mockup(expanded: true)))])
            PanelBoard(title: "Dark · expanded", items: [("Actual PanelView", AnyView(F.mockup(expanded: true)))], dark: true)
        }
    }
}

/// 1 · Collapsed by default, light and dark; low battery leaf; a long list scrolling at 6 rows.
struct PanelCollapsed_Previews: PreviewProvider {
    static var previews: some View {
        HStack(alignment: .top, spacing: 0) {
            PanelBoard(title: "Dark · collapsed", items: [("Actual PanelView", AnyView(F.mockup(expanded: false)))], dark: true)
            collapsedBoard
        }
    }

    private static var collapsedBoard: some View {
        PanelBoard(title: "Collapsed · leaf · six-row viewport", items: [
            ("Light · collapsed", AnyView(F.mockup(expanded: false))),
            ("Low battery mode active", AnyView(F.panel(F.threadStore(F.workingThreads, power: .lowBattery), F.codexStore(.mockup), F.claudeStore(.noModels)))),
            ("Nine threads · 6-row scroll", AnyView(F.panel(F.threadStore(F.manyThreads), F.codexStore(.codexOnly), F.claudeStore(.notSetUp), expanded: true))),
            ("Production cap 720 · usage scrolls", AnyView(F.mockup(expanded: true, maxHeight: 720))),
        ])
    }
}

/// 2 · Round 13 empty and first-launch states.
struct PanelEmptyStates_Previews: PreviewProvider {
    static var previews: some View {
        PanelBoard(title: "Round 13 · empty and first launch", items: [
            ("No T3 found", AnyView(F.panel(F.threadStore([], health: .unavailable(error: "Database file not found"), readProblem: .notFound), F.codexStore(.codexOnly), F.claudeStore(.notSetUp)))),
            ("No usage accounts", AnyView(F.panel(F.threadStore(F.workingThreads), F.codexStore(.none), F.claudeStore(.notSetUp)))),
            ("Nothing set up yet", AnyView(F.panel(F.threadStore([], health: .unavailable(error: "Database file not found"), readProblem: .notFound), F.codexStore(.none), F.claudeStore(.notSetUp)))),
            ("All quiet (healthy)", AnyView(F.panel(F.threadStore([]), F.codexStore(.codexOnly), F.claudeStore(.notSetUp)))),
        ])
    }
}

/// 3 · Round 13 errors and stale: red is a real failure, stale is gray.
struct PanelErrorStates_Previews: PreviewProvider {
    static var previews: some View {
        PanelBoard(title: "Round 13 · errors and stale", items: [
            ("T3 read failing", AnyView(F.panel(F.threadStore(F.workingThreads, health: .stale(lastGood: Date().addingTimeInterval(-180), error: "database is locked"), readProblem: .unreadable), F.codexStore(.codexOnly), F.claudeStore(.notSetUp)))),
            ("Account refresh failed", AnyView(F.panel(F.threadStore(F.workingThreads), F.codexStore(.failedRetained), F.claudeStore(.notSetUp)))),
            ("Stale only (no failure)", AnyView(F.panel(F.threadStore(F.workingThreads), F.codexStore(.none), F.claudeStore(.staleOnly)))),
            ("Can’t keep the Mac awake", AnyView(F.panel(F.threadStore(F.workingThreads, power: .assertionFailure), F.codexStore(.codexOnly), F.claudeStore(.notSetUp)))),
            ("Claude paused", AnyView(F.panel(F.threadStore(F.workingThreads), F.codexStore(.none), F.claudeStore(.paused)))),
        ])
    }
}

/// 4 · Single-provider hiding and configured providers that fail.
struct PanelProviders_Previews: PreviewProvider {
    static var previews: some View {
        PanelBoard(title: "Providers · hidden when not set up, visible when failing", items: [
            ("Codex only", AnyView(F.panel(F.threadStore(F.workingThreads), F.codexStore(.codexOnly), F.claudeStore(.notSetUp)))),
            ("Claude only", AnyView(F.panel(F.threadStore(F.workingThreads), F.codexStore(.none), F.claudeStore(.withModels)))),
            ("codex2 login required · claude login", AnyView(F.panel(F.threadStore(F.workingThreads), F.codexStore(.loginRequired), F.claudeStore(.loginRequired)))),
            ("codex2 executable missing · claude failed, retained", AnyView(F.panel(F.threadStore(F.workingThreads), F.codexStore(.executableMissing), F.claudeStore(.failedRetained)))),
            ("One-window account at 90%", AnyView(F.panel(F.threadStore(F.workingThreads), F.codexStore(.oneWindow), F.claudeStore(.notSetUp)))),
        ])
    }
}

/// 5 · Claude model limits under every setting.
struct PanelModelLimits_Previews: PreviewProvider {
    static var previews: some View {
        PanelBoard(title: "Claude › Model limits", items: [
            ("Automatic · reports models", AnyView(F.panel(F.threadStore([]), F.codexStore(.none), F.claudeStore(.withModels), models: .automatic))),
            ("Automatic · reports none", AnyView(F.panel(F.threadStore([]), F.codexStore(.none), F.claudeStore(.noModels), models: .automatic))),
            ("Hidden", AnyView(F.panel(F.threadStore([]), F.codexStore(.none), F.claudeStore(.withModels), models: .hidden))),
            ("Text only", AnyView(F.panel(F.threadStore([]), F.codexStore(.none), F.claudeStore(.withModels), models: .textOnly))),
            ("Full bars", AnyView(F.panel(F.threadStore([]), F.codexStore(.none), F.claudeStore(.withModels), models: .fullBars))),
        ])
    }
}

/// 7 · 1.0c account nicknames: the mockup's headers, and a 24-character nickname.
struct PanelNicknames_Previews: PreviewProvider {
    static var previews: some View {
        PanelBoard(title: "Accounts › nicknames", items: [
            ("Mockup · Personal / Work / claude", AnyView(F.panel(F.threadStore([]), F.codexStore(.mockup), F.claudeStore(.noModels),
                                                                  nicknames: [.codex: "Personal", .codex2: "Work"]))),
            ("24-character nicknames", AnyView(F.panel(F.threadStore([]), F.codexStore(.mockup), F.claudeStore(.noModels),
                                                           nicknames: [.codex: "Personal laptop account", .codex2: "Example work subscription", .claude: "Max plan on the studio"]))),
        ])
    }
}

/// 8 · B50 delegated agents: collapsed under their parent, then one group expanded.
struct PanelNestedAgents_Previews: PreviewProvider {
    static var previews: some View {
        PanelBoard(title: "Delegated agents", items: [
            ("Groups collapsed", AnyView(F.panel(F.threadStore(F.nestedThreads), F.codexStore(.none), F.claudeStore(.notSetUp), expanded: true))),
            ("One group expanded", AnyView(F.panel(F.threadStore(F.nestedThreads), F.codexStore(.none), F.claudeStore(.notSetUp),
                                                   expanded: true, expandedGroups: ["10"]))),
        ])
    }
}

struct AntigravityLongRows_Previews: PreviewProvider {
    static var previews: some View {
        ForEach([DynamicTypeSize.large, .xLarge, .accessibility1], id: \.self) { size in
            VStack(spacing: 12) {
                ForEach([false, true], id: \.self) { stale in
                    UsageWindowRow(account: "antigravity", item: UsageWindowItem(id: "future", label: "A long Antigravity quota family · weekly",
                        window: F.window(10_080, 100, resetsIn: 500_000), retainedAge: stale ? 3_600 : nil), now: Date(), provider: "antigravity", slot: "antigravity")
                }
            }.frame(width: 348).padding(16).environment(\.dynamicTypeSize, size)
        }
    }
}

/// DV1 · Devin: current, last known, reset since the reading, not recognized and not reported.
struct DevinBlock_Previews: PreviewProvider {
    static func store(_ outcome: DevinUsageOutcome) -> DevinUsageStore {
        let store = DevinUsageStore(read: { _ in outcome })
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        return store
    }

    static func reading(age: TimeInterval, used: Double = 13, resetsIn: TimeInterval = 3 * 86_400) -> DevinUsageOutcome {
        let fetched = Date().addingTimeInterval(-age)
        let window = UsageWindow(durationMinutes: 10_080, usedPercent: used, resetsAt: Date().addingTimeInterval(resetsIn), observedAt: fetched)
        return .reading(DevinUsageReading(fetchedAt: fetched, weekly: window, weeklyReported: true))
    }

    static var previews: some View {
        PanelBoard(title: "Devin", items: [
            ("Current", reading(age: 600)),
            ("Last known", reading(age: 3 * 3_600, used: 82)),
            ("Reset since the reading", reading(age: 2 * 86_400, used: 64, resetsIn: -3_600)),
            ("Not recognized", .failed(.unrecognized)),
            ("Not reported", .reading(DevinUsageReading(fetchedAt: Date().addingTimeInterval(-900), weekly: nil, weeklyReported: false))),
        ].map { title, outcome in
            (title, AnyView(DevinAccountBlock(store: store(outcome), name: "Devin", now: Date()).frame(width: 348).padding(16)))
        })
    }
}

/// 6 · Text size, contrast, transparency and motion variants.
struct PanelAccessibility_Previews: PreviewProvider {
    static var previews: some View {
        PanelBoard(title: "Accessibility variants", items: [
            ("xLarge", AnyView(F.mockup(expanded: true).environment(\.dynamicTypeSize, .xLarge))),
            ("accessibility1", AnyView(F.mockup(expanded: false).environment(\.dynamicTypeSize, .accessibility1))),
            ("Increase Contrast", AnyView(F.mockup(expanded: false).environment(\._colorSchemeContrast, .increased))),
            ("Reduce Transparency", AnyView(F.mockup(expanded: false).environment(\._accessibilityReduceTransparency, true))),
            ("Reduce Motion", AnyView(F.mockup(expanded: false).environment(\._accessibilityReduceMotion, true))),
        ])
    }
}
#endif
