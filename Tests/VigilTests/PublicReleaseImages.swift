import AppKit
import SwiftUI
import Testing
@testable import Vigil

/// Explicit opt-in. Only inert stores and hidden hosting windows; no screen capture.
@MainActor
@Suite("Public release images")
struct PublicReleaseImages {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIGIL_RENDER_RELEASE"] == "1"))
    func render() throws {
        let f = ClarityFixture()
        defer { f.stop() }
        f.settings.codex2Enabled = false
        let sample = PreviewFixtures.codexSnapshot(.codex)
        let now = Date()
        f.codex.seedForPreview(.codex, snapshot: CodexUsageSnapshot(
            limitID: sample.limitID, fiveHour: sample.fiveHour, weekly: sample.weekly,
            accountID: sample.accountID, receivedAt: sample.receivedAt,
            bankedResets: BankedResets(count: 2, soonestExpiry: now.addingTimeInterval(3 * 86_400))))
        f.claude.seedForPreview(PreviewFixtures.claudeReading(models: false))
        f.threads.seedForPreview(threads: [
            PreviewFixtures.thread("example-review", "Review the settings changes", .waiting, minutes: 3, project: "Example app"),
            PreviewFixtures.thread("example-tests", "Run the test suite", .working, minutes: 8, project: "Example app")
        ], health: .ok(at: Date()))
        let panel = PanelView(store: f.threads, usageStore: f.codex, claudeUsageStore: f.claude,
                              settings: f.settings, maxHeight: 700, startsExpanded: true)
            .frame(width: 380, height: 510).environment(\.colorScheme, .light)
            .environment(\._accessibilityReduceMotion, true)
            .background(Color(nsColor: .windowBackgroundColor))
        _ = try clarityHostedPNG(panel, size: CGSize(width: 380, height: 510), name: "release-panel")
        let settings = SettingsView(settings: f.settings, shortcut: f.shortcut,
            notificationAccess: f.notificationAccess, recordShortcut: {}, pane: .notifications)
            .frame(width: 540, height: 640).environment(\.colorScheme, .light)
        _ = try clarityHostedPNG(settings, size: CGSize(width: 540, height: 640), name: "release-settings")
        var menuCodex = MenuBarFixtures.codex
        menuCodex.bankedResets = BankedResets(count: 2, soonestExpiry: now.addingTimeInterval(3 * 86_400))
        let presentation = MenuBarReadoutFormatter.resolve(MenuBarInput(
            aggregate: .working, counts: AttentionCounts(working: 1, waiting: 0, unknown: 0),
            awakeLine: "Keeping Mac awake · agents working", codex: menuCodex,
            codex2: MenuBarAccountInput(account: .codex2, availability: .notSetUp),
            claude: MenuBarFixtures.account(.claude, fiveHour: 8, weekly: 55),
            preferences: MenuBarPreferences(mode: .both,
                limits: MenuBarLimit.migrate(["codexFiveHour", "claudeFiveHour"]),
                badges: [.codex: MenuBarAccountBadge.none]), now: now))
        let image = MenuBarImageRenderer.image(for: presentation, height: 24)
        let strip = HStack(spacing: 14) {
            Image(nsImage: image).renderingMode(.template)
            Text("12:00").font(.system(size: 13))
        }.padding(12).background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, .light)
        _ = try clarityPNG(strip, "release-menu-bar", scale: 3)
    }
}
