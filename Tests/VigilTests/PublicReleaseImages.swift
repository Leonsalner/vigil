import AppKit
import SwiftUI
import Testing
@testable import Vigil

/// Explicit opt-in. Canned data and hidden hosting windows; no screen capture.
@MainActor
@Suite("Public release images")
struct PublicReleaseImages {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIGIL_RENDER_RELEASE"] == "1"))
    func render() async throws {
        let now = Date()
        let home = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/release-image-home-\(UUID().uuidString)", isDirectory: true)
        let files = FileManager.default
        for folder in [".codex-secondary", ".claude-alt"] {
            try files.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        defer { try? files.removeItem(at: home) }

        let threads = PreviewFixtures.threadStore([
            PreviewFixtures.thread("example-review", "Review the settings changes", .waiting, minutes: 3, project: "Example app"),
            PreviewFixtures.thread("example-tests", "Run the test suite", .working, minutes: 8, project: "Example app"),
        ], health: .ok(at: now))
        let codex = CodexUsageStore(clock: { ContinuousClock.now }, wallClock: { now },
                                   probe: { _ in throw CodexUsageError.executableUnavailable }, homeCheck: { _ in true })
        let claude = claudeStore(.claude, now: now)
        let claude2 = claudeStore(.claude2, now: now)
        let antigravity = AntigravityUsageStore(clock: { ContinuousClock.now }, wallClock: { now },
            probe: { throw AntigravityUsageError.executableUnavailable }, setupCheck: { .init(executableExists: true) })
        let devinReading = DevinUsageReading(fetchedAt: now, weekly: window(10_080, used: 37, resetsIn: 3 * 86_400, now: now),
                                             weeklyReported: true)
        let devin = DevinUsageStore(wallClock: { now }, read: { _ in .reading(devinReading) })
        let storage = ClarityStorage()
        typealias Key = SettingsStore.Key
        for key in [Key.codexEnabled, Key.codex2Enabled, Key.claudeEnabled, Key.claude2Enabled,
                    Key.antigravityEnabled, Key.devinEnabled] {
            storage.set(true, forKey: key)
        }
        storage.set("~/.codex-secondary", forKey: Key.codex2ConfigDirectory)
        storage.set("~/.claude-alt", forKey: Key.claude2ConfigDirectory)
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude,
                                     claude2Store: claude2, antigravityStore: antigravity, devinStore: devin, userHome: home)
        let shortcut = PanelShortcutController(settings: settings, registrar: ClarityRegistrar(), action: {})
        let notificationAccess = NotificationAccess(client: FixedNotificationClient(.notAllowedYet), observesActivation: false)

        let expiry = now.addingTimeInterval(3 * 86_400)
        codex.seedForPreview(.codex, snapshot: CodexUsageSnapshot(limitID: "codex",
            fiveHour: window(300, used: 42, resetsIn: 8_000, now: now),
            weekly: window(10_080, used: 72, resetsIn: 4 * 86_400, now: now), receivedAt: now,
            bankedResets: BankedResets(count: 2, soonestExpiry: expiry)))
        codex.seedForPreview(.codex2, snapshot: CodexUsageSnapshot(limitID: "codex",
            fiveHour: window(300, used: 63, resetsIn: 2_760, now: now),
            weekly: window(10_080, used: 18, resetsIn: 5 * 86_400, now: now), receivedAt: now,
            bankedResets: BankedResets(count: 1, soonestExpiry: now.addingTimeInterval(5 * 86_400))))
        claude.seedForPreview(claudeReading(fiveHour: 8, weekly: 55, now: now))
        claude2.seedForPreview(claudeReading(fiveHour: 24, weekly: 61, now: now))
        let geminiFiveHour = bucket("gemini-5h", group: "Gemini", kind: "5h", used: 28, resetsIn: 12_600, now: now)
        let geminiWeekly = bucket("gemini-weekly", group: "Gemini", kind: "weekly", used: 49, resetsIn: 2 * 86_400, now: now)
        let shared = bucket("3p-weekly", group: "Claude & GPT", kind: "weekly", used: 17, resetsIn: 2 * 86_400, now: now)
        antigravity.seedForPreview(.init(buckets: [geminiFiveHour, geminiWeekly, shared], receivedAt: now))

        // As in the Devin preview, complete one read of the injected value with no timer,
        // filesystem reader, provider process, cache or history.
        devin.start(scheduleTimer: false)
        let deadline = ContinuousClock.now + .seconds(2)
        while devin.row.isRefreshing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        devin.stop()
        try #require(devin.row.reading == devinReading)

        settings.menuBarLimits = [
            MenuBarLimit(.codex, .window(.fiveHour)): nil,
            MenuBarLimit(.codex2, .window(.fiveHour)): nil,
            MenuBarLimit(.claude, .window(.fiveHour)): nil,
            MenuBarLimit(.claude2, .window(.fiveHour)): nil,
            MenuBarLimit(.antigravity, .window(.bucket(geminiFiveHour.id))): nil,
            MenuBarLimit(.antigravity, .window(.bucket(geminiWeekly.id))): nil,
            MenuBarLimit(.devin, .window(.weekly)): nil,
        ]

        let panelSize = CGSize(width: PanelView.width, height: 935)
        let panel = PanelView(store: threads, usageStore: codex, claudeUsageStore: claude, settings: settings,
                              maxHeight: panelSize.height, startsExpanded: true)
            .frame(width: panelSize.width, height: panelSize.height, alignment: .top)
            .environment(\.colorScheme, .light)
            .environment(\._accessibilityReduceMotion, true)
            .background(Color(nsColor: .windowBackgroundColor))
        _ = try clarityHostedPNG(panel, size: panelSize, name: "release-panel")

        let settingsSize = CGSize(width: SettingsPane.accounts.size.width, height: 1144)
        let accounts = SettingsView(settings: settings, shortcut: shortcut, notificationAccess: notificationAccess,
                                    recordShortcut: {}, pane: .accounts)
            .frame(width: settingsSize.width, height: settingsSize.height)
            .environment(\.colorScheme, .light)
        _ = try clarityHostedPNG(accounts, size: settingsSize, name: "release-settings")

        let input = MenuBarInputAdapter.input(threads: threads, codex: codex, claude: claude, settings: settings, now: now)
        let presentation = MenuBarReadoutFormatter.resolve(input)
        let image = MenuBarImageRenderer.image(for: presentation, height: 24)
        let strip = HStack(spacing: 14) {
            Image(nsImage: image).renderingMode(.template)
            Text("12:00").font(.system(size: 13))
        }.padding(12).background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, .light)
        _ = try clarityPNG(strip, "release-menu-bar", scale: 3)

        let setupSize = SetupWindowController.size
        let setup = SetupView(flow: SetupFlow(settings: settings), settings: settings,
            notificationAccess: notificationAccess,
            environment: SetupEnvironment(t3SettingsURL: home.appendingPathComponent("no-t3/settings.json"),
                                          user: "example", antigravityDetected: { true }, helperURL: { nil }),
            openSettings: {})
            .environment(\.colorScheme, .light)
            .environment(\._accessibilityReduceMotion, true)
            .background(Color(nsColor: .windowBackgroundColor))
        _ = try clarityHostedPNG(setup, size: setupSize, name: "release-setup")
    }

    private func claudeStore(_ account: ClaudeAccountID, now: Date) -> ClaudeUsageStore {
        ClaudeUsageStore(account: account, clock: { ContinuousClock.now }, wallClock: { now },
            probe: { throw ClaudeUsageError.executableUnavailable },
            setupCheck: { .init(configExists: true, executableExists: true) })
    }

    private func claudeReading(fiveHour: Double, weekly: Double, now: Date) -> ClaudeUsageReading {
        ClaudeUsageReading(
            fiveHour: .value(window(300, used: fiveHour, resetsIn: 13_800, now: now)),
            weekly: .value(window(10_080, used: weekly, resetsIn: 5 * 86_400, now: now)),
            modelScoped: [], legacyModels: [:], account: ClaudeAccountInfo(),
            subscriptionType: nil, receivedAt: now, claudeVersion: nil
        )
    }

    private func window(_ duration: Int, used: Double, resetsIn: TimeInterval, now: Date) -> UsageWindow {
        UsageWindow(durationMinutes: duration, usedPercent: used, resetsAt: now.addingTimeInterval(resetsIn), observedAt: now)
    }

    private func bucket(_ id: String, group: String, kind: String, used: Double, resetsIn: TimeInterval, now: Date) -> AntigravityBucket {
        AntigravityBucket(id: id, name: group, group: group, description: "", rawWindow: kind,
                          usedPercent: used, resetsAt: now.addingTimeInterval(resetsIn), observedAt: now)
    }
}
