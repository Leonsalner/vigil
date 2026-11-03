#if DEBUG
import AppKit
import SwiftUI

/// Actual-size status item fixtures (1.0d), drawn by the production formatter and renderer on
/// light and dark bar strips. Fixture states only; nothing here feeds production logic.
enum MenuBarFixtures {
    static let now = Date()

    static func window(_ percent: Double, minutes: Int = 300, age: TimeInterval = 60) -> UsageWindow {
        UsageWindow(durationMinutes: minutes, usedPercent: percent, resetsAt: now.addingTimeInterval(7_200),
                    observedAt: now.addingTimeInterval(-age))
    }

    static func account(
        _ ref: AccountRef, fiveHour: Double? = nil, weekly: Double? = nil, models: [(String, String, Double)] = [],
        nickname: String? = nil, failure: String? = nil, hasReading: Bool = true, stale: Bool = false
    ) -> MenuBarAccountInput {
        var windows: [MenuBarWindowInput] = []
        if let fiveHour { windows.append(.init(kind: .fiveHour, window: window(fiveHour))) }
        if let weekly { windows.append(.init(kind: .weekly, window: window(weekly, minutes: 10_080))) }
        for (id, name, percent) in models { windows.append(.init(kind: .model(id), name: name, window: window(percent, minutes: 10_080))) }
        return MenuBarAccountInput(account: ref, nickname: nickname, failure: failure,
                                   accountStale: stale || failure != nil, age: hasReading ? 60 : nil,
                                   receivedAt: hasReading ? now.addingTimeInterval(-60) : nil, windows: windows)
    }

    static let codex = account(.codex, fiveHour: 42, weekly: 61, nickname: "Personal")
    static let codex2 = account(.codex2, weekly: 81, nickname: "Work")
    static let claude = account(.claude, fiveHour: 20, weekly: 92, models: [("opus", "Opus", 64)])

    static func presentation(
        aggregate: AggregateState = .working, waiting: Int = 0, items: [String] = [],
        mode: MenuBarMode? = nil, show: MenuBarShowUsage = .always, labels: MenuBarLabelStyle = .marksAndTags,
        codex: MenuBarAccountInput = codex, codex2: MenuBarAccountInput = codex2, claude: MenuBarAccountInput = claude
    ) -> MenuBarPresentation {
        MenuBarReadoutFormatter.resolve(MenuBarInput(
            aggregate: aggregate, counts: AttentionCounts(working: 1, waiting: waiting, unknown: 0),
            awakeLine: "Keeping Mac awake · agents working", codex: codex, codex2: codex2, claude: claude,
            preferences: MenuBarPreferences(mode: mode ?? (items.isEmpty ? .status : .both), limits: MenuBarLimit.migrate(items),
                                            showUsage: show, labels: labels),
            now: now))
    }

    /// Every pre-B43 item name, migrated like a saved selection.
    static let legacyAll = ["codexFiveHour", "codexWeekly", "codex2FiveHour", "codex2Weekly",
                            "claudeFiveHour", "claudeWeekly", "claudeOpusWeekly", "tightest"]

    static let rows: [(String, MenuBarPresentation)] = [
        ("Usage", presentation(items: ["tightest"], mode: .usage)),
        ("Both idle", presentation(aggregate: .idle, items: ["tightest"], mode: .both)),
        ("Waiting", presentation(aggregate: .waiting, waiting: 1)),
        ("Working", presentation(aggregate: .working)),
        ("Unknown", presentation(aggregate: .unknown)),
        ("Idle", presentation(aggregate: .idle)),
        ("Waiting · 3", presentation(aggregate: .waiting, waiting: 3)),
        ("Waiting · 99+", presentation(aggregate: .waiting, waiting: 140)),
        ("One slot · Codex 2 weekly", presentation(items: ["codex2Weekly"])),
        ("Defaults, short windows", presentation(items: ["codexFiveHour", "codex2FiveHour", "claudeFiveHour"])),
        ("Defaults, ≥ 75%", presentation(items: ["codexFiveHour", "codex2FiveHour", "claudeFiveHour"], show: .atLeast75,
                                                     codex2: account(.codex2, weekly: 60))),
        ("Many: all items", presentation(items: legacyAll)),
        ("Plain text, defaults", presentation(items: ["codexFiveHour", "codex2FiveHour", "claudeFiveHour"], labels: .plainText)),
        ("Plain text, all items", presentation(items: legacyAll, labels: .plainText)),
        ("Stale retained", presentation(items: ["codexFiveHour"], codex: account(.codex, fiveHour: 88, stale: true))),
        ("Failed, no data (!)", presentation(items: ["codexFiveHour", "tightest"],
                                                codex: account(.codex, failure: "Probe timed out", hasReading: false),
                                                codex2: MenuBarAccountInput(account: .codex2, availability: .notSetUp))),
        ("Partial coverage", presentation(items: ["tightest"], codex: account(.codex, failure: "Login required", hasReading: false))),
        ("Long model name", presentation(items: ["tightest"],
                                         claude: account(.claude, models: [("x", "Sonnet Extended Reasoning Preview", 97)]))),
        ("999+%", presentation(items: ["codexFiveHour"], codex: account(.codex, fiveHour: 1_250))),
    ]
}

private struct StatusItemStrip: View {
    let presentation: MenuBarPresentation
    let dark: Bool

    var body: some View {
        let height = NSStatusBar.system.thickness
        let image = MenuBarImageRenderer.image(for: presentation, height: height)
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            Image(nsImage: image)
                .renderingMode(.template)
                .foregroundStyle(dark ? Color.white : Color.black)
                .frame(width: MenuBarImageRenderer.length(for: presentation), height: height)
                .background(Color.primary.opacity(0.04))
            Text("⌁ 12:00").font(.system(size: 13)).foregroundStyle(dark ? .white : .black).padding(.horizontal, 8)
        }
        .frame(width: max(520, MenuBarImageRenderer.length(for: presentation) + 80), height: height)
        .background(dark ? Color(white: 0.16) : Color(white: 0.93))
    }
}

struct MenuBarStatusItem_Previews: PreviewProvider {
    static var previews: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("1.0d status item fixtures · actual size · production renderer").font(.headline)
            ForEach(MenuBarFixtures.rows.indices, id: \.self) { index in
                let row = MenuBarFixtures.rows[index]
                HStack(spacing: 10) {
                    Text(row.0).font(.caption).frame(width: 190, alignment: .leading)
                    StatusItemStrip(presentation: row.1, dark: false)
                    StatusItemStrip(presentation: row.1, dark: true)
                    Text("\(Int(MenuBarImageRenderer.length(for: row.1))) pt").font(.caption.monospacedDigit())
                }
            }
            Text("Tooltip · nickname").font(.headline).padding(.top, 8)
            Text(MenuBarFixtures.presentation(items: ["codexFiveHour", "codex2FiveHour", "claudeFiveHour"]).tooltip)
                .font(.caption).textSelection(.enabled)
        }
        .padding(16)
        .fixedSize()
    }
}

#endif
