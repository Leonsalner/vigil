#if DEBUG
import AppKit
import SwiftUI

// Ideate-stage design canvas (2026-09-25). Static mockups of distinct panel directions over
// identical content, laid out as comparison boards. Preview-only: nothing here is used by the
// app, and no store, probe, T3 read or power assertion is involved.

// MARK: - Content

@MainActor
enum Idea {
    struct Window: Identifiable {
        let id: String
        let label: String
        let window: UsageWindow
        var staleAge: String?

        var percent: String { UsageFormat.percent(window.usedPercent) }
        var reset: String { UsageFormat.reset(window.resetsAt, used: window.usedPercent, now: Date()) }
        /// The reset text without its "Resets " prefix, for column layouts.
        var shortReset: String { reset.hasPrefix("Resets ") ? String(reset.dropFirst(7)) : reset }
    }

    struct Status {
        let text: String
        var isError = false
        var retry = false
    }

    struct Account: Identifiable {
        var id: String { name }
        let name: String
        let email: String
        var windows: [Window]
        var models = 0
        var status: Status?
    }

    struct Content {
        var glyph = "exclamationmark.circle.fill"
        var glyphColor: Color = .orange
        var summary = "2 working · 1 waiting · 1 unknown"
        var summaryDetail: String?
        var headline = "1 thread needs you"
        var headlineDetail: String? = "2 working · 1 unknown"
        var expandable = true
        var holding = true
        var keepAwake = "Keeping the Mac awake — 2 threads working"
        /// Short folded keep-awake line (round 3); nil derives it from `holding`.
        var awakeLine: String?
        var manual = false
        var lowBattery: String?
        var accounts: [Account]
        var footer = "Updated " + Date().formatted(date: .omitted, time: .shortened)
    }

    static func w(_ minutes: Int, _ percent: Double, _ seconds: TimeInterval) -> UsageWindow {
        PreviewFixtures.window(minutes, percent, resetsIn: seconds)
    }

    static let codex = Account(name: "codex", email: "personal@example.com", windows: [
        Window(id: "5h", label: "5 hours", window: w(300, 42, 2 * 3_600 + 14 * 60)),
        Window(id: "wk", label: "Weekly", window: w(10_080, 76, 3 * 86_400)),
    ])
    /// Carries one retained (stale) window next to a fresh one (D4).
    static let codex2 = Account(name: "codex2", email: "work@example.com", windows: [
        Window(id: "5h", label: "5 hours", window: w(300, 63, 47 * 60), staleAge: "12m"),
        Window(id: "wk", label: "Weekly", window: w(10_080, 18, 4 * 86_400 + 3_600)),
    ])
    static let claude = Account(name: "claude", email: "personal@example.com", windows: [
        Window(id: "5h", label: "5 hours", window: w(300, 8, 4 * 3_600)),
        Window(id: "wk", label: "Weekly", window: w(10_080, 55, 5 * 86_400)),
    ], models: 2)

    static let busy = Content(accounts: [codex, codex2, claude])

    static var codexOnly: Content {
        var content = busy
        content.accounts = [codex, codex2]
        return content
    }

    static var claudeOnly: Content {
        var content = busy
        content.accounts = [claude]
        return content
    }

    static let quiet = Content(
        glyph: "moon.stars", glyphColor: .secondary,
        summary: "All quiet", summaryDetail: "Nothing is working or waiting on you",
        headline: "All quiet", headlineDetail: "Nothing is working or waiting on you",
        expandable: false, holding: false, keepAwake: "Not holding — all threads idle",
        accounts: [codex, codex2, claude]
    )

    static var trouble: Content {
        var failing = codex2
        failing.windows = failing.windows.map { var window = $0; window.staleAge = "14m"; return window }
        failing.status = Status(text: "Timed out · updated 14m ago")
        var paused = claude
        paused.status = Status(text: "Claude paused after unexpected activity", retry: true)
        return Content(
            glyph: "exclamationmark.triangle.fill", glyphColor: .orange,
            summary: "T3 data stale · 3m", summaryDetail: "database is locked",
            headline: "T3 data stale · 3m", headlineDetail: "database is locked",
            expandable: true, keepAwake: "Keeping the Mac awake — tracking lost, retrying; releasing in 7m",
            accounts: [codex, failing, paused],
            footer: "T3 last good " + Date().addingTimeInterval(-180).formatted(date: .omitted, time: .shortened)
        )
    }

    static let states: [(String, Content)] = [
        ("Busy · all accounts", busy),
        ("Codex only", codexOnly),
        ("Claude only", claudeOnly),
        ("All quiet", quiet),
        ("Trouble · stale, failed, paused", trouble),
    ]
}

// MARK: - Shared chrome

private struct IdeaHeader: View {
    let content: Idea.Content
    var showsGlyph = true

    var body: some View {
        HStack(spacing: 8) {
            if showsGlyph {
                Image(systemName: content.glyph)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(content.glyphColor)
                    .frame(width: 24)
            }
            Text("Vigil").font(.headline)
            Spacer()
            Image(systemName: "gearshape")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

private struct IdeaSummaryRow: View {
    let content: Idea.Content

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: content.glyph)
                .foregroundStyle(content.glyphColor)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(content.summary).font(.body.weight(.medium)).monospacedDigit()
                if let detail = content.summaryDetail {
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if content.expandable { IdeaChevron() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

private struct IdeaChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

private struct IdeaKeepAwake: View {
    let content: Idea.Content
    var compact = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: content.holding ? "cup.and.heat.waves.fill" : "moon.zzz")
                .foregroundStyle(content.holding ? Color.accentColor : Color.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: compact ? 6 : 10) {
                Text(content.keepAwake)
                    .font(compact ? .callout : .body)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Keep awake until I dismiss", isOn: .constant(false))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.callout)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, compact ? 8 : 12)
    }
}

private struct IdeaUsageHeader: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Usage").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            Label("Refresh", systemImage: "arrow.clockwise")
                .font(.callout)
                .foregroundStyle(Color.accentColor)
        }
    }
}

private struct IdeaStale: View {
    let age: String
    var iconOnly = false
    var color: Color = .orange

    var body: some View {
        Label(iconOnly ? age : "stale · \(age)", systemImage: "clock.badge.exclamationmark")
            .font(.callout)
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

private struct IdeaModelsRow: View {
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right").font(.callout.weight(.semibold))
            Text("Model limits · \(count)").font(.callout)
            Spacer()
        }
        .foregroundStyle(.secondary)
    }
}

private struct IdeaAccountStatus: View {
    let status: Idea.Status?

    var body: some View {
        if let status {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                UsageStatusLine(text: status.text, isError: status.isError)
                if status.retry {
                    Spacer(minLength: 4)
                    Button("Retry Claude") {}.controlSize(.small)
                }
            }
        }
    }
}

private struct IdeaFooter: View {
    let content: Idea.Content

    var body: some View {
        HStack {
            Text(content.footer).font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button("Quit") {}.controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}


// MARK: - Round 2 · Calm refinements
//
// Round 1 (commit cc6516a) compared refined / calm / ledger / rings; the user chose Calm:
// no status glyph repeated in the header, a thread headline, few dividers, threads collapsed.
// Round 2 varies the usage rows, the keep-awake block and the footer/settings placement.

struct CalmStyle {
    enum Rows { case calmV1, fullBarInlineReset, longBarBesideReset }
    enum KeepAwake { case twoRows, oneRow, folded }
    enum Footer { case footer, gearMenu }

    var rows: Rows = .fullBarInlineReset
    var keepAwake: KeepAwake = .oneRow
    var footer: Footer = .footer
    /// Proposed: "after agents finish, stay awake N min" as the one directly reachable setting.
    var finishGraceInline = false
    /// Round 3: what opens the "right now" keep-awake menu when the block is folded.
    enum AwakeTrigger { case headerCup, awakeLine }
    var awakeTrigger: AwakeTrigger = .headerCup
    /// Round 6: bar colors. `.accent` = accent < 70%, orange 70–89%, red ≥ 90% (production);
    /// `.quiet` = neutral bars until 70%, so color only ever means "look here".
    enum Palette { case accent, quiet, blue75, teal70, tealAlarm }
    var palette: Palette = .accent
    /// Round 6: where the low battery mode indicator lives.
    enum Leaf { case line, header, none }
    var leaf: Leaf = .line
    /// Round 7: status color roles. `.today` orange waiting + orange stale; `.opus` orange
    /// = needs you only, stale gray; `.astra` indigo = needs you, orange = caution (stale).
    enum Status { case today, opus, astra }
    var status: Status = .today
    /// Round 7: panel surface. `.window` = flat window color (rounds 1–6); `.popover` = the
    /// real NSPopover material; `.recessed` = material + faint usage tint, no divider;
    /// `.grouped` = material + soft per-account surfaces.
    enum Surface { case window, popover, recessed, grouped }
    var surface: Surface = .window
    /// Round 7: draw hover fills on the headline row and the awake line.
    var showsHover = false
    /// Round 9: the expanded thread list design (collapsed = not shown).
    enum Threads { case collapsed, oneLine, twoLine, grouped }
    var threads: Threads = .collapsed
}

private struct Calm2Panel: View {
    let content: Idea.Content
    var style = CalmStyle()
    @Environment(\.colorScheme) private var colorScheme

    private var isDark: Bool { colorScheme == .dark }

    private var glyphColor: Color {
        guard content.glyph == "exclamationmark.circle.fill" else { return content.glyphColor }
        return style.status == .astra ? .indigo : .orange
    }

    private var staleColor: Color { style.status == .opus ? .secondary : .orange }

    private func barColor(_ percent: Double) -> Color {
        switch style.palette {
        case .blue75: return percent >= 90 ? .red : percent >= 75 ? .orange : .blue
        case .teal70: return percent >= 90 ? .red : percent >= 70 ? .orange : .teal
        case .tealAlarm: return percent >= 90 ? .red : .teal
        case .accent, .quiet: return UsageBar.color(for: percent)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            headline
            if style.threads != .collapsed { IdeaThreadList(style: style.threads) }
            if style.keepAwake != .folded { keepAwake }
            if style.surface == .recessed {
                Color.clear.frame(height: 6)
            } else {
                Divider().padding(.top, 6)
            }
            VStack(alignment: .leading, spacing: style.surface == .grouped ? 10 : 18) {
                IdeaUsageHeader()
                ForEach(content.accounts) { account in
                    VStack(alignment: .leading, spacing: 9) {
                        UsageAccountHeader(name: account.name, isRefreshing: false)
                        ForEach(account.windows) { row($0) }
                        if account.models > 0 { IdeaModelsRow(count: account.models) }
                        IdeaAccountStatus(status: account.status)
                    }
                    .padding(style.surface == .grouped ? 8 : 0)
                    .background {
                        if style.surface == .grouped {
                            RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(isDark ? 0.045 : 0.025))
                        }
                    }
                }
            }
            .padding(16)
            .background {
                if style.surface == .recessed { Color.primary.opacity(isDark ? 0.05 : 0.035) }
            }
            if style.footer == .footer {
                Divider()
                IdeaFooter(content: content)
            }
        }
    }

    // MARK: Header and headline

    private var header: some View {
        HStack(spacing: 12) {
            Text("Vigil").font(.headline)
            if style.leaf == .header, content.lowBattery != nil {
                Image(systemName: "leaf.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
                    .help("Vigil low battery mode is on")
                    .accessibilityLabel("Vigil low battery mode active")
            }
            Spacer()
            if style.keepAwake == .folded, style.awakeTrigger == .headerCup {
                // The "right now" keep-awake menu: manual hold and a one-time finish grace.
                Image(systemName: content.holding ? "cup.and.heat.waves.fill" : "cup.and.heat.waves")
                    .foregroundStyle(content.holding ? Color.accentColor : Color.secondary)
                    .padding(4)
                    .background(Circle().fill(Color.accentColor.opacity(content.manual ? 0.18 : 0)))
                    .help("Keep awake")
            }
            Image(systemName: "gearshape")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var headlineDetail: String? {
        var parts = [content.headlineDetail].compactMap { $0 }
        if style.footer == .gearMenu, content.footer.hasPrefix("Updated") {
            parts.append("T3 " + content.footer.lowercased())
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var headline: some View {
        VStack(alignment: .leading, spacing: 2) {
            // The chevron sits on the headline line only: it opens the thread list, nothing else.
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: content.glyph)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(glyphColor)
                    .frame(width: 24)
                Text(content.headline).font(.title2.weight(.semibold))
                Spacer(minLength: 4)
                if content.expandable {
                    IdeaChevron().rotationEffect(.degrees(style.threads == .collapsed ? 0 : 90))
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                if let detail = headlineDetail {
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
                if style.keepAwake == .folded {
                    HStack(spacing: 4) {
                        Label(content.awakeLine ?? (content.holding ? "Mac kept awake" : "Mac may sleep"),
                              systemImage: content.holding ? "cup.and.heat.waves.fill" : "moon.zzz")
                        if style.awakeTrigger == .awakeLine {
                            Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(content.holding ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, style.showsHover ? 6 : 0)
                    .padding(.vertical, style.showsHover ? 2 : 0)
                    .background(Capsule().fill(Color.primary.opacity(style.showsHover ? 0.05 : 0)))
                    .padding(.horizontal, style.showsHover ? -6 : 0)
                    .help(content.keepAwake)
                    if let lowBattery = content.lowBattery, style.leaf == .line {
                        Label(lowBattery, systemImage: "leaf.fill")
                            .font(.callout)
                            .foregroundStyle(.green)
                    }
                }
            }
            .padding(.leading, 34)
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 12)
    }

    // MARK: Keep awake

    @ViewBuilder
    private var keepAwake: some View {
        switch style.keepAwake {
        case .twoRows:
            VStack(alignment: .leading, spacing: 0) {
                IdeaKeepAwake(content: content, compact: true)
                if style.finishGraceInline { finishGrace.padding(.leading, 50).padding(.bottom, 6) }
            }
        case .oneRow:
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: content.holding ? "cup.and.heat.waves.fill" : "moon.zzz")
                        .foregroundStyle(content.holding ? Color.accentColor : Color.secondary)
                        .frame(width: 24)
                    Text(content.keepAwake)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Toggle("Keep awake until I dismiss", isOn: .constant(false))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .help("Keep awake until I dismiss")
                }
                if style.finishGraceInline { finishGrace.padding(.leading, 34) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        case .folded:
            EmptyView()
        }
    }

    private var finishGrace: some View {
        HStack(spacing: 4) {
            Text("After agents finish, stay awake").foregroundStyle(.secondary)
            HStack(spacing: 2) {
                Text("5 min")
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .foregroundStyle(Color.accentColor)
        }
        .font(.callout)
    }

    // MARK: Usage rows

    @ViewBuilder
    private func row(_ window: Idea.Window) -> some View {
        switch style.rows {
        case .calmV1:
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(window.label).font(.body)
                    if let age = window.staleAge { IdeaStale(age: age) }
                    Spacer(minLength: 4)
                    Text(window.percent).font(.body.weight(.semibold).monospacedDigit())
                    Text("used").font(.callout).foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    UsageBar(window: window.window, height: 6).frame(width: 112)
                    Text(window.reset).font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }
        case .fullBarInlineReset:
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(window.label).font(.body)
                    Text("·").foregroundStyle(.tertiary)
                    Text(window.reset).font(.callout).foregroundStyle(.secondary)
                    if let age = window.staleAge { IdeaStale(age: age, color: staleColor) }
                    Spacer(minLength: 4)
                    Text(window.percent).font(.title3.weight(.semibold).monospacedDigit())
                    Text("used").font(.callout).foregroundStyle(.secondary)
                }
                switch style.palette {
                case .accent: UsageBar(window: window.window, height: 7)
                case .quiet: QuietBar(window: window.window)
                default: PaletteBar(window: window.window, color: barColor(window.window.usedPercent))
                }
            }
        case .longBarBesideReset:
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(window.label).font(.body)
                    if let age = window.staleAge { IdeaStale(age: age) }
                    Spacer(minLength: 4)
                    Text(window.percent).font(.title3.weight(.semibold).monospacedDigit())
                    Text("used").font(.callout).foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    UsageBar(window: window.window, height: 7)
                    Text(window.shortReset)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 86, alignment: .trailing)
                }
            }
        }
    }
}

// MARK: - Settings menu mock

/// A drawn stand-in for the gear menu (a real `Menu` cannot be shown open in a static preview).
private struct IdeaMenuMock: View {
    var includesQuit = false
    var includesFinishGrace = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            section("Keep awake")
            if includesFinishGrace { item("After agents finish", "5 min", proposed: true) }
            item("Waiting grace", "5 min")
            item("Unknown retry", "10 min")
            item("Battery cutoff", "20%", note: "5–50%")
            item("Low battery mode", "Auto < 30%", proposed: true)
            Divider().padding(.vertical, 5)
            section("Refresh")
            item("T3 poll interval", "2 s")
            item("Usage refresh", "Every 5 min")
            if includesQuit {
                Divider().padding(.vertical, 5)
                HStack {
                    Text("Quit Vigil")
                    Spacer()
                    Text("⌘Q").foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
        }
        .font(.body)
        .padding(.vertical, 6)
        .frame(width: 290)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private func section(_ title: String) -> some View {
        Text(title)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
    }

    private func item(_ title: String, _ value: String, proposed: Bool = false, note: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title)
            if proposed {
                Text("proposed")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))
            }
            if let note {
                Text(note).font(.caption).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            Text(value).foregroundStyle(.secondary)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }
}

// MARK: - Boards

private struct IdeaFrame: View {
    let content: AnyView

    var body: some View {
        content
            .frame(width: PanelView.width)
            .background(Color(nsColor: .windowBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }
}

/// Captioned items side by side on a neutral canvas.
private struct IdeaBoard: View {
    let title: String
    let items: [(caption: String, view: AnyView)]
    var perRow = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(title).font(.title2.weight(.semibold))
            ForEach(Array(stride(from: 0, to: items.count, by: perRow)), id: \.self) { start in
                HStack(alignment: .top, spacing: 32) {
                    ForEach(start..<min(start + perRow, items.count), id: \.self) { index in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(items[index].caption).font(.headline).foregroundStyle(.secondary)
                            items[index].view
                        }
                    }
                }
            }
        }
        .padding(32)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

@MainActor
private func panel(_ content: Idea.Content, _ style: CalmStyle) -> AnyView {
    AnyView(IdeaFrame(content: AnyView(Calm2Panel(content: content, style: style))))
}

@MainActor
private func panelWithMenu(_ content: Idea.Content, _ style: CalmStyle, quitInMenu: Bool) -> AnyView {
    AnyView(HStack(alignment: .top, spacing: 16) {
        IdeaFrame(content: AnyView(Calm2Panel(content: content, style: style)))
        IdeaMenuMock(includesQuit: quitInMenu, includesFinishGrace: !style.finishGraceInline)
            .padding(.top, 30)
    })
}

// One provider per board so RenderPreview (first item only) can reach each.

struct IdeaRound2Rows_Previews: PreviewProvider {
    static var previews: some View {
        IdeaBoard(title: "Round 2 · Usage rows (Calm)", items: [
            ("A · Calm v1: short 6 pt bar", panel(Idea.busy, CalmStyle(rows: .calmV1))),
            ("B · Full bar, reset inline", panel(Idea.busy, CalmStyle(rows: .fullBarInlineReset))),
            ("C · Long bar, reset beside", panel(Idea.busy, CalmStyle(rows: .longBarBesideReset))),
        ])
    }
}

struct IdeaRound2KeepAwake_Previews: PreviewProvider {
    static var previews: some View {
        IdeaBoard(title: "Round 2 · Keep-awake block (rows B)", items: [
            ("1 · Two rows", panel(Idea.busy, CalmStyle(keepAwake: .twoRows))),
            ("2 · One row, trailing switch", panel(Idea.busy, CalmStyle(keepAwake: .oneRow))),
            ("3 · Folded into headline", panel(Idea.busy, CalmStyle(keepAwake: .folded))),
            ("3 · Folded · all quiet", panel(Idea.quiet, CalmStyle(keepAwake: .folded))),
        ])
    }
}

struct IdeaRound2Settings_Previews: PreviewProvider {
    static var previews: some View {
        IdeaBoard(title: "Round 2 · Footer and settings", items: [
            ("F1 · Footer kept; everything in gear", panelWithMenu(Idea.busy, CalmStyle(), quitInMenu: false)),
            ("F2 · No footer; Quit in gear", panelWithMenu(Idea.busy, CalmStyle(footer: .gearMenu), quitInMenu: true)),
            ("S · Finish grace one click away", panelWithMenu(Idea.busy, CalmStyle(footer: .gearMenu, finishGraceInline: true), quitInMenu: true)),
        ])
    }
}

struct IdeaRound2States_Previews: PreviewProvider {
    static var previews: some View {
        IdeaBoard(title: "Round 2 · States (rows B, one-row keep-awake, footer)",
                  items: Idea.states.map { ($0.0, panel($0.1, CalmStyle())) })
    }
}
// MARK: - Round 3 · Keep awake: "right now" menu vs defaults

// Round 2 picks: rows B, keep-awake folded, no footer, and finish grace / low battery mode /
// 5% cutoff proposed for 1.0. Round 3 splits keep-awake into a "right now" menu (manual hold,
// one-time finish grace) and the gear menu's defaults, so nothing appears twice.

enum MenuEntry {
    case header(String)
    case info(String)
    case check(String, Bool)
    case item(String, String, note: String? = nil)
    case note(String)
    case separator
    case action(String, String)
}

/// A drawn stand-in for a native menu (a real `Menu` cannot be shown open in a static preview).
private struct MenuMock: View {
    let entries: [MenuEntry]
    var width: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(entries.indices, id: \.self) { entry(entries[$0]) }
        }
        .font(.body)
        .padding(.vertical, 6)
        .frame(width: width)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    @ViewBuilder
    private func entry(_ entry: MenuEntry) -> some View {
        switch entry {
        case .header(let title):
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 3)
        case .info(let text):
            Text(text).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10).padding(.vertical, 4)
        case .check(let title, let on):
            HStack(spacing: 6) {
                Image(systemName: "checkmark").font(.callout.weight(.semibold)).opacity(on ? 1 : 0)
                Text(title)
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
        case .item(let title, let value, let note):
            HStack(spacing: 6) {
                Text(title)
                if let note { Text(note).font(.caption).foregroundStyle(.tertiary) }
                Spacer(minLength: 8)
                Text(value).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
        case .note(let text):
            Text(text).font(.callout).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10).padding(.vertical, 3)
        case .separator:
            Divider().padding(.vertical, 5)
        case .action(let title, let shortcut):
            HStack {
                Text(title)
                Spacer()
                Text(shortcut).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
        }
    }
}

extension Idea {
    static let awakeMenu: [MenuEntry] = [
        .header("Right now"),
        .info("Mac awake — 2 threads working"),
        .separator,
        .check("Automatic", true),
        .check("Keep awake until I dismiss", false),
        .separator,
        .header("After agents finish · this time"),
        .check("Default · 5 min", true),
        .check("15 min", false),
        .check("30 min", false),
        .check("1 hour", false),
        .check("Don’t wait", false),
        .separator,
        .note("Defaults live in ⚙ Settings"),
    ]

    static let gearMenu: [MenuEntry] = [
        .header("Keep-awake defaults"),
        .item("After agents finish", "5 min"),
        .item("Waiting on you", "5 min"),
        .item("Tracking lost", "10 min"),
        .item("Battery cutoff", "20%", note: "5–50%"),
        .separator,
        .header("Low battery mode"),
        .item("Turn on", "Auto below 30%"),
        .note("Off · On · Auto below 20/30/40%. Polls T3 every 10 s, usage every 15 min, graces 1 min."),
        .separator,
        .header("Refresh"),
        .item("T3 poll interval", "2 s"),
        .item("Usage refresh", "Every 5 min"),
        .separator,
        .action("Quit Vigil", "⌘Q"),
    ]

    static let noFooter = CalmStyle(keepAwake: .folded, footer: .gearMenu)

    static var working: Content {
        var content = busy
        content.awakeLine = "Mac awake · 2 working"
        return content
    }

    static var waitingGrace: Content {
        var content = busy
        content.headlineDetail = nil
        content.accounts = [codex, claude]
        content.keepAwake = "Keeping the Mac awake — waiting on you; releasing in 3m 12s"
        content.awakeLine = "Mac awake · waiting on you, 3m left"
        return content
    }

    static var finishGrace: Content {
        var content = quiet
        content.holding = true
        content.keepAwake = "Keeping the Mac awake — agents finished; releasing in 4m 05s"
        content.awakeLine = "Mac awake · agents finished, 4m left"
        content.accounts = [codex, claude]
        return content
    }

    static var manualHold: Content {
        var content = quiet
        content.holding = true
        content.manual = true
        content.keepAwake = "Keeping the Mac awake — until you dismiss it"
        content.awakeLine = "Kept awake until you dismiss"
        content.accounts = [codex, claude]
        return content
    }

    static var batteryCutoff: Content {
        var content = busy
        content.holding = false
        content.keepAwake = "Not holding — battery 14%, below the 20% cutoff"
        content.awakeLine = "Mac may sleep · battery 14%, under 20% cutoff"
        content.accounts = [codex, claude]
        return content
    }

    static var lowBatteryMode: Content {
        var content = busy
        content.awakeLine = "Mac awake · 2 working"
        content.lowBattery = "Low battery mode · 27% · slower refresh"
        content.accounts = [codex, claude]
        return content
    }
}

@MainActor
private func panel(_ content: Idea.Content, _ style: CalmStyle, menu: [MenuEntry], width: CGFloat = 300) -> AnyView {
    AnyView(HStack(alignment: .top, spacing: 16) {
        IdeaFrame(content: AnyView(Calm2Panel(content: content, style: style)))
        MenuMock(entries: menu, width: width).padding(.top, 30)
    })
}

struct IdeaRound3Menus_Previews: PreviewProvider {
    static var previews: some View {
        var inline = Idea.noFooter
        inline.awakeTrigger = .awakeLine
        return IdeaBoard(title: "Round 3 · Keep awake: right now vs defaults", items: [
            ("X · Cup button in the header opens “right now”", panel(Idea.working, Idea.noFooter, menu: Idea.awakeMenu)),
            ("Y · The awake line itself opens “right now”", panel(Idea.working, inline, menu: Idea.awakeMenu)),
            ("⚙ · Gear holds the defaults (+ Quit)", panel(Idea.working, Idea.noFooter, menu: Idea.gearMenu, width: 330)),
        ])
    }
}

struct IdeaRound3AwakeStates_Previews: PreviewProvider {
    static var previews: some View {
        IdeaBoard(title: "Round 3 · Keep-awake states (folded, cup in header, no footer)", items: [
            ("Working", panel(Idea.working, Idea.noFooter)),
            ("Waiting on you · grace", panel(Idea.waitingGrace, Idea.noFooter)),
            ("Agents finished · grace (proposed)", panel(Idea.finishGrace, Idea.noFooter)),
            ("Manual hold", panel(Idea.manualHold, Idea.noFooter)),
            ("Battery cutoff", panel(Idea.batteryCutoff, Idea.noFooter)),
            ("Low battery mode (proposed)", panel(Idea.lowBatteryMode, Idea.noFooter)),
        ])
    }
}
// MARK: - Round 4 · Astra G1 applied

// Round 3 feedback: drop the cup, keep a small arrow (Astra: the whole awake line is the
// menu button); merge the graces into "After agents stop"; momentary holds live in memory;
// low battery mode gets presets plus Custom…; freshness reads "T3 updated"; stale is spelled out.

extension Idea {
    static let lineStyle: CalmStyle = {
        var style = CalmStyle(keepAwake: .folded, footer: .gearMenu)
        style.awakeTrigger = .awakeLine
        return style
    }()

    static let rightNowMenu: [MenuEntry] = [
        .check("Automatic", true),
        .check("Until I dismiss", false),
        .check("For 1 hour", false),
        .separator,
        .item("This stop", "Default · 5 min"),
        .separator,
        .note("Manual holds ignore battery cutoff"),
    ]

    static let thisStopMenu: [MenuEntry] = [
        .check("Default · 5 min", true),
        .check("15 minutes", false),
        .check("30 minutes", false),
        .check("1 hour", false),
        .check("Don’t wait", false),
    ]

    static let gearMenu4: [MenuEntry] = [
        .header("Keep-awake defaults"),
        .item("After agents stop", "5 min"),
        .item("Tracking lost", "10 min"),
        .item("Battery cutoff", "20%", note: "5–50%"),
        .separator,
        .item("Low battery mode", "Auto below 30%"),
        .separator,
        .header("Refresh"),
        .item("T3 poll interval", "2 s"),
        .item("Usage refresh", "Every 5 min"),
        .separator,
        .action("Quit Vigil", "⌘Q"),
    ]

    static let lowBatteryMenu: [MenuEntry] = [
        .check("Off", false),
        .check("On · while on battery", false),
        .check("Auto below 20%", false),
        .check("Auto below 30%", true),
        .check("Auto below 40%", false),
        .separator,
        .note("10 s polling · 15 min usage · 1 min graces"),
        .action("Custom…", ""),
    ]

    static func awake(_ base: Content, _ line: String, holding: Bool = true, manual: Bool = false,
                      keepAwake: String? = nil, lowBattery: String? = nil) -> Content {
        var content = base
        content.accounts = [codex, claude]
        content.awakeLine = line
        content.holding = holding
        content.manual = manual
        content.lowBattery = lowBattery
        if let keepAwake { content.keepAwake = keepAwake }
        return content
    }

    static var trackingLost: Content {
        var content = trouble
        content.accounts = [codex, claude]
        content.awakeLine = "Mac awake · tracking lost, 9m left"
        return content
    }

    static let round4States: [(String, Content)] = [
        ("Working", awake(busy, "Mac awake · 2 working")),
        ("Waiting on you · grace", awake(waitingGrace, "Mac awake · waiting, 4m left")),
        ("Agents stopped · grace", awake(finishGrace, "Mac awake · stopped, 4m left")),
        ("For 1 hour", awake(quiet, "Mac awake · 58m left", manual: true)),
        ("Until I dismiss", awake(quiet, "Kept awake until dismissed", manual: true)),
        ("Tracking lost", trackingLost),
        ("Battery cutoff", awake(busy, "May sleep · battery below 20%", holding: false)),
        ("Idle · grace over", awake(quiet, "May sleep · no agents working", holding: false)),
        ("Low battery mode", awake(busy, "Mac awake · 2 working", lowBattery: "Low battery mode")),
    ]
}

@MainActor
private func panel(_ content: Idea.Content, _ style: CalmStyle, menus: [[MenuEntry]]) -> AnyView {
    AnyView(HStack(alignment: .top, spacing: 12) {
        IdeaFrame(content: AnyView(Calm2Panel(content: content, style: style)))
        ForEach(menus.indices, id: \.self) { index in
            MenuMock(entries: menus[index], width: 250).padding(.top, 30 + CGFloat(index) * 24)
        }
    })
}

struct IdeaRound4Menus_Previews: PreviewProvider {
    static var previews: some View {
        let working = Idea.awake(Idea.busy, "Mac awake · 2 working")
        return IdeaBoard(title: "Round 4 · Awake line opens “right now”; gear holds defaults", items: [
            ("Awake line ⌄ → right now → This stop ›", panel(working, Idea.lineStyle, menus: [Idea.rightNowMenu, Idea.thisStopMenu])),
            ("⚙ → defaults → Low battery mode ›", panel(working, Idea.lineStyle, menus: [Idea.gearMenu4, Idea.lowBatteryMenu])),
        ])
    }
}

struct IdeaRound4States_Previews: PreviewProvider {
    static var previews: some View {
        IdeaBoard(title: "Round 4 · Awake-line states (Astra strings)",
                  items: Idea.round4States.map { ($0.0, panel($0.1, Idea.lineStyle)) }, perRow: 5)
    }
}
// MARK: - Round 5 · Menu cleanup and the Custom window

// Round 4 feedback: define "this stop"; no dividers around single items; no "5–50%" hint on
// the cutoff; Custom… opens a small settings window.

extension Idea {
    static let rightNowMenu5: [MenuEntry] = [
        .check("Automatic", true),
        .check("Until I dismiss", false),
        .check("For 1 hour", false),
        .item("When agents stop", "5 min"),
    ]

    /// Submenu title states the definition once: a stop is the last working agent stopping.
    static let whenAgentsStopMenu: [MenuEntry] = [
        .note("After the last working agent stops, finished or waiting on you. This time only."),
        .check("Default · 5 min", true),
        .check("15 minutes", false),
        .check("30 minutes", false),
        .check("1 hour", false),
        .check("Don’t wait", false),
    ]

    static let gearMenu5: [MenuEntry] = [
        .header("Keep awake"),
        .item("After agents stop", "5 min"),
        .item("Tracking lost", "10 min"),
        .item("Battery cutoff", "20%"),
        .item("Low battery mode", "Below 30%"),
        .header("Refresh"),
        .item("T3 poll interval", "2 s"),
        .item("Usage refresh", "Every 5 min"),
        .action("Quit Vigil", "⌘Q"),
    ]

    static let lowBatteryMenu5: [MenuEntry] = [
        .check("Off", false),
        .check("On battery", false),
        .check("Below 20%", false),
        .check("Below 30%", true),
        .check("Below 40%", false),
        .action("Custom…", ""),
    ]
}

/// A drawn stand-in for the small "Low Battery Mode" settings window (label: control columns,
/// no row dividers).
private struct LowBatteryWindowMock: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ForEach([Color.red, .yellow, .gray.opacity(0.4)], id: \.self) { Circle().fill($0).frame(width: 12, height: 12) }
                Spacer()
                Text("Low Battery Mode").font(.headline)
                Spacer()
                Color.clear.frame(width: 52, height: 1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                row("Turn on", "Below 30%")
                row("T3 polling", "Every 10 s")
                row("Usage refresh", "Every 15 min")
                row("Graces at most", "1 min")
            }
            .padding(.horizontal, 24)
            .padding(.top, 6)
            Text("Only ever slows Vigil down. Manual holds are unaffected.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 24)
                .padding(.top, 14)
            HStack {
                Spacer()
                Text("Restore Defaults")
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
            }
            .padding(20)
        }
        .frame(width: 380)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.22), radius: 16, y: 6)
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).gridColumnAlignment(.trailing)
            HStack(spacing: 4) {
                Text(value)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.07)))
        }
    }
}

struct IdeaRound5_Previews: PreviewProvider {
    static var previews: some View {
        let working = Idea.awake(Idea.busy, "Mac awake · 2 working")
        return IdeaBoard(title: "Round 5 · Menus without single-item dividers; Custom window", items: [
            ("Awake line ⌄ → right now → When agents stop ›", panel(working, Idea.lineStyle, menus: [Idea.rightNowMenu5, Idea.whenAgentsStopMenu])),
            ("⚙ → defaults → Low battery mode ›", panel(working, Idea.lineStyle, menus: [Idea.gearMenu5, Idea.lowBatteryMenu5])),
            ("Custom… → window", AnyView(LowBatteryWindowMock().padding(.top, 30))),
        ], perRow: 2)
    }
}
// MARK: - Round 6 · Color, dark mode, leaf, Custom as submenus

/// Neutral until 70%, then the production orange/red.
private struct QuietBar: View {
    let window: UsageWindow

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(window.usedPercent >= 70 ? UsageBar.color(for: window.usedPercent) : Color.primary.opacity(0.55))
                    .frame(width: geometry.size.width * window.barFraction)
            }
        }
        .frame(height: 7)
        .accessibilityHidden(true)
    }
}

/// A drawn strip of the macOS menu bar with Vigil's item, optionally carrying the leaf.
private struct MenuBarMock: View {
    var leaf: Bool

    var body: some View {
        HStack(spacing: 14) {
            Spacer()
            HStack(spacing: 2) {
                Image(systemName: "exclamationmark.circle.fill")
                if leaf { Image(systemName: "leaf.fill").font(.caption2) }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.1)))
            Image(systemName: "wifi")
            Image(systemName: "battery.25percent")
            Text("Thu 11:50")
        }
        .font(.body)
        .padding(.horizontal, 12)
        .frame(width: PanelView.width, height: 26)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.9))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

extension Idea {
    /// One window per color band: 42 (accent), 76 (orange), 93 (red).
    static var colorDemo: Content {
        var hot = claude
        hot.windows[0] = Window(id: "5h", label: "5 hours", window: w(300, 93, 3_600))
        var content = busy
        content.accounts = [codex, hot]
        content.awakeLine = "Mac awake · 2 working"
        return content
    }

    static var colorDemoLowBattery: Content {
        var content = colorDemo
        content.lowBattery = "Low battery mode"
        return content
    }

    static let lowBatteryMenu6: [MenuEntry] = [
        .check("Off", false),
        .check("On battery", false),
        .check("Below 20%", false),
        .check("Below 30%", true),
        .check("Below 40%", false),
        .item("Custom", ""),
    ]

    static let customMenu6: [MenuEntry] = [
        .item("T3 polling", "10 s"),
        .item("Usage refresh", "15 min"),
        .item("Automatic grace cap", "1 min"),
        .action("Restore defaults", ""),
    ]

    static let pollingMenu6: [MenuEntry] = [
        .check("5 s", false),
        .check("10 s", true),
        .check("30 s", false),
        .check("60 s", false),
    ]
}

@MainActor
private func darkPanel(_ content: Idea.Content, _ style: CalmStyle) -> AnyView {
    AnyView(IdeaFrame(content: AnyView(Calm2Panel(content: content, style: style)))
        .environment(\.colorScheme, .dark))
}

struct IdeaRound6Color_Previews: PreviewProvider {
    static var previews: some View {
        var quiet = Idea.lineStyle
        quiet.palette = .quiet
        return IdeaBoard(title: "Round 6 · Color and dark mode (bars at 42 / 76 / 93%)", items: [
            ("Accent colors · light (today)", panel(Idea.colorDemo, Idea.lineStyle)),
            ("Accent colors · dark", darkPanel(Idea.colorDemo, Idea.lineStyle)),
            ("Quiet bars · light", panel(Idea.colorDemo, quiet)),
            ("Quiet bars · dark", darkPanel(Idea.colorDemo, quiet)),
        ])
    }
}

struct IdeaRound6Leaf_Previews: PreviewProvider {
    static var previews: some View {
        var header = Idea.lineStyle
        header.leaf = .header
        var none = Idea.lineStyle
        none.leaf = .none
        return IdeaBoard(title: "Round 6 · Where low battery mode shows; Custom as submenus", items: [
            ("L1 · Line under the headline", panel(Idea.colorDemoLowBattery, Idea.lineStyle)),
            ("L2 · Leaf next to “Vigil”", panel(Idea.colorDemoLowBattery, header)),
            ("L3 · Leaf in the menu bar icon", AnyView(VStack(alignment: .leading, spacing: 8) {
                MenuBarMock(leaf: true)
                IdeaFrame(content: AnyView(Calm2Panel(content: Idea.colorDemoLowBattery, style: none)))
            })),
            ("⚙ › Low battery mode › Custom › T3 polling ›", AnyView(HStack(alignment: .top, spacing: 12) {
                MenuMock(entries: Idea.lowBatteryMenu6, width: 200)
                MenuMock(entries: Idea.customMenu6, width: 250).padding(.top, 118)
                MenuMock(entries: Idea.pollingMenu6, width: 110).padding(.top, 118)
            }.padding(.top, 30))),
        ], perRow: 4)
    }
}
// MARK: - Round 7 · G2 advisor options (Opus 5.5 medium + Astra low) on the real material

/// The real NSPopover surface: a vibrant `.popover` NSVisualEffectView that follows the
/// SwiftUI color scheme. Rounds 1–6 used the flat window background, which the app never shows.
private struct PopoverMaterial: NSViewRepresentable {
    let dark: Bool

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }
}

/// A 7 pt capsule in any palette over the label-color track the advisors proposed.
private struct PaletteBar: View {
    let window: UsageWindow
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(nsColor: .quaternaryLabelColor))
                Capsule().fill(color).frame(width: geometry.size.width * window.barFraction)
            }
        }
        .frame(height: 7)
        .accessibilityHidden(true)
    }
}

extension Idea {
    /// Bars at 42 / 72 / 63 (stale) / 18 / 93 / 80: 72 separates 70 from 75, 80 separates
    /// the single-alarm teal from the others.
    static var round7: Content {
        var main = codex
        main.windows[1] = Window(id: "wk", label: "Weekly", window: w(10_080, 72, 3 * 86_400))
        var hot = claude
        hot.windows = [
            Window(id: "5h", label: "5 hours", window: w(300, 93, 3_600)),
            Window(id: "wk", label: "Weekly", window: w(10_080, 80, 5 * 86_400)),
        ]
        var content = busy
        content.accounts = [main, codex2, hot]
        content.awakeLine = "Mac awake · 2 working"
        return content
    }

    static func r7(_ palette: CalmStyle.Palette, _ status: CalmStyle.Status, surface: CalmStyle.Surface = .popover) -> CalmStyle {
        var style = lineStyle
        style.palette = palette
        style.status = status
        style.surface = surface
        return style
    }
}

@MainActor
private func materialPanel(_ content: Idea.Content, _ style: CalmStyle, dark: Bool) -> AnyView {
    AnyView(
        Calm2Panel(content: content, style: style)
            .frame(width: PanelView.width)
            .background(style.surface == .window ? AnyView(Color(nsColor: .windowBackgroundColor)) : AnyView(PopoverMaterial(dark: dark)))
            .environment(\.colorScheme, dark ? .dark : .light)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    )
}

struct IdeaRound7Palettes_Previews: PreviewProvider {
    static var previews: some View {
        let options: [(String, CalmStyle)] = [
            ("Today · accent bars, orange for everything", Idea.r7(.accent, .today, surface: .window)),
            ("Opus · fixed blue, orange 75, orange = needs you", Idea.r7(.blue75, .opus)),
            ("Astra · teal, orange 70, indigo = needs you", Idea.r7(.teal70, .astra)),
            ("Opus alt · teal, red only at 90", Idea.r7(.tealAlarm, .opus)),
        ]
        return IdeaBoard(title: "Round 7 · Bar + status palettes (bars 42/72/63/18/93/80) on the real popover material",
                         items: options.map { ($0.0 + " · light", materialPanel(Idea.round7, $0.1, dark: false)) }
                            + options.map { ($0.0 + " · dark", materialPanel(Idea.round7, $0.1, dark: true)) },
                         perRow: 4)
    }
}

struct IdeaRound7Surfaces_Previews: PreviewProvider {
    static var previews: some View {
        var hover = Idea.r7(.blue75, .opus)
        hover.showsHover = true
        let options: [(String, CalmStyle)] = [
            ("Flat window color (rounds 1–6)", Idea.r7(.blue75, .opus, surface: .window)),
            ("A · Native popover material", Idea.r7(.blue75, .opus)),
            ("B · Material + recessed usage", Idea.r7(.blue75, .opus, surface: .recessed)),
            ("C · Material + grouped accounts", Idea.r7(.blue75, .opus, surface: .grouped)),
        ]
        return IdeaBoard(title: "Round 7 · Background / surface (Opus palette), light and dark",
                         items: options.map { ($0.0 + " · light", materialPanel(Idea.round7, $0.1, dark: false)) }
                            + options.map { ($0.0 + " · dark", materialPanel(Idea.round7, $0.1, dark: true)) },
                         perRow: 4)
    }
}
// MARK: - Motion lab (interactive; click in the Xcode canvas)

/// Compares the advisors' motion feels on the chosen palette (blue → orange → red at 90).
/// Buttons stand in for a user Refresh and a background poll; the chevron toggles a thread list.
private struct MotionLab: View {
    enum Feel: String, CaseIterable, Identifiable {
        case afterRefresh = "Only after Refresh (Astra)"
        case anyChange = "Any real change (Opus)"
        case minimal = "Minimal"
        var id: String { rawValue }
    }

    @State private var feel: Feel = .afterRefresh
    @State private var step = 0
    @State private var showsThreads = false
    @State private var orangeAt: Double = 75
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let sets: [[Double]] = [[42, 72, 93], [58, 81, 97], [12, 64, 88]]
    private var values: [Double] { Self.sets[step % Self.sets.count] }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Motion lab").font(.title2.weight(.semibold))
            Picker("Feel", selection: $feel) {
                ForEach(Feel.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Orange from", selection: $orangeAt) {
                Text("70%").tag(70.0)
                Text("75%").tag(75.0)
            }
            .pickerStyle(.segmented)
            .frame(width: 200)
            HStack {
                Button("You pressed Refresh") { change(userInitiated: true) }
                Button("Background update") { change(userInitiated: false) }
            }
            panel
                .frame(width: PanelView.width)
                .background(PopoverMaterial(dark: false))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
            Text(reduceMotion ? "Reduce Motion is on: everything updates instantly." : "Popover open/close is not shown here; it is AppKit's own animation.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(width: 520)
    }

    private func change(userInitiated: Bool) {
        let animation: Animation?
        switch feel {
        case .afterRefresh: animation = userInitiated ? .easeOut(duration: 0.24) : nil
        case .anyChange: animation = .spring(response: 0.35, dampingFraction: 1.0)
        case .minimal: animation = nil
        }
        withAnimation(reduceMotion ? nil : animation) { step += 1 }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                let animation: Animation = feel == .anyChange ? .snappy(duration: 0.25) : .easeOut(duration: 0.16)
                withAnimation(reduceMotion ? nil : animation) { showsThreads.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text("1 thread needs you").font(.title2.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showsThreads ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(16)
            if showsThreads {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(["Polish the 1.0 panel layout", "Approve migration for usage cadence", "Investigate outside-click dismissal"], id: \.self) {
                        Text($0).font(.callout).lineLimit(1)
                    }
                }
                .padding(.horizontal, 50)
                .padding(.bottom, 12)
                .transition(feel == .anyChange ? .opacity.combined(with: .move(edge: .top)) : .opacity)
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(zip(["5 hours", "Weekly", "Claude 5 hours"], values)), id: \.0) { label, value in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(label)
                            Spacer()
                            Text("\(Int(value))%")
                                .font(.title3.weight(.semibold).monospacedDigit())
                                .contentTransition(feel == .minimal ? .identity : .numericText(value: value))
                            Text("used").font(.callout).foregroundStyle(.secondary)
                        }
                        PaletteBar(window: PreviewFixtures.window(300, value, resetsIn: 3_600), color: color(value))
                    }
                }
            }
            .padding(16)
        }
    }

    private func color(_ percent: Double) -> Color {
        percent >= 90 ? .red : percent >= orangeAt ? .orange : .blue
    }
}

struct IdeaMotionLab_Previews: PreviewProvider {
    static var previews: some View { MotionLab() }
}
// MARK: - Round 8 · Menu bar item, glyph sets, app icon

/// A drawn macOS menu bar strip with neighbouring items and Vigil's item on the left.
private struct MenuBarStrip<Item: View>: View {
    let dark: Bool
    @ViewBuilder let item: Item

    var body: some View {
        HStack(spacing: 16) {
            Spacer()
            item
            Image(systemName: "wifi")
            Image(systemName: "battery.75percent")
            Text("Thu 13:25")
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(dark ? Color.white : Color.black)
        .padding(.horizontal, 12)
        .frame(width: 400, height: 26)
        .background(dark ? Color(white: 0.16) : Color(white: 0.93))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

enum GlyphSet: String, CaseIterable, Identifiable {
    case today = "Today"
    case matched = "Matched to panel"
    case eye = "Eye family"
    case minimal = "Dots"
    var id: String { rawValue }

    /// waiting, working, unknown, idle
    var symbols: [String] {
        switch self {
        case .today: return ["bell.badge.fill", "gearshape.2.fill", "questionmark.circle", "eye"]
        case .matched: return ["exclamationmark.circle.fill", "bolt.circle.fill", "questionmark.circle.fill", "eye"]
        case .eye: return ["eye.trianglebadge.exclamationmark.fill", "eye.fill", "eye.slash", "eye"]
        case .minimal: return ["exclamationmark.circle.fill", "circle.fill", "questionmark.circle", "circle"]
        }
    }
}

enum MenuBarReadout: String, CaseIterable, Identifiable {
    case iconOnly = "Icon only (today)"
    case highest = "Icon + highest usage"
    case account = "Icon + one account (5 h · week)"
    case threads = "Icon + thread count"
    case bars = "Icon + mini bars"
    var id: String { rawValue }
}

private struct MenuBarItem: View {
    let symbol: String
    let readout: MenuBarReadout
    var held = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            if held { Image(systemName: "cup.and.heat.waves.fill").font(.system(size: 10)) }
            switch readout {
            case .iconOnly: EmptyView()
            case .highest: Text("76%").monospacedDigit()
            case .account: Text("42 · 72%").monospacedDigit()
            case .threads: Text("1 · 2").monospacedDigit()
            case .bars:
                VStack(spacing: 2) {
                    mini(0.42)
                    mini(0.72)
                }
            }
        }
    }

    private func mini(_ fraction: Double) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(0.25)).frame(width: 22, height: 4)
            Capsule().fill(Color.primary).frame(width: 22 * fraction, height: 4)
        }
    }
}

private struct AppIconCandidate: View {
    let symbol: String
    let colors: [Color]
    var symbolColor: Color = .white

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            Image(systemName: symbol)
                .font(.system(size: 58, weight: .semibold))
                .foregroundStyle(symbolColor)
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
        }
        .frame(width: 128, height: 128)
        .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
    }
}

struct IdeaRound8MenuBar_Previews: PreviewProvider {
    static let states = ["Waiting", "Working", "Unknown", "Idle"]

    static var previews: some View {
        VStack(alignment: .leading, spacing: 28) {
            Text("Round 8 · Menu bar item").font(.title2.weight(.semibold))

            Text("Glyph sets (waiting / working / unknown / idle), light and dark").font(.headline).foregroundStyle(.secondary)
            ForEach(GlyphSet.allCases) { set in
                HStack(spacing: 14) {
                    Text(set.rawValue).font(.callout.weight(.semibold)).frame(width: 130, alignment: .leading)
                    ForEach(0..<4, id: \.self) { index in
                        VStack(spacing: 4) {
                            MenuBarStrip(dark: false) { MenuBarItem(symbol: set.symbols[index], readout: .iconOnly) }.frame(width: 150)
                            MenuBarStrip(dark: true) { MenuBarItem(symbol: set.symbols[index], readout: .iconOnly) }.frame(width: 150)
                            Text(states[index]).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Text("Configurable readout (Settings › Menu bar shows …), proposed; “matched” glyphs").font(.headline).foregroundStyle(.secondary)
            ForEach(MenuBarReadout.allCases) { readout in
                HStack(spacing: 14) {
                    Text(readout.rawValue).font(.callout.weight(.semibold)).frame(width: 230, alignment: .leading)
                    MenuBarStrip(dark: false) { MenuBarItem(symbol: "exclamationmark.circle.fill", readout: readout) }
                    MenuBarStrip(dark: true) { MenuBarItem(symbol: "bolt.circle.fill", readout: readout, held: true) }
                }
            }
            Text("Dark strip also shows a small cup when Vigil is holding the Mac awake (option).")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(32)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

struct IdeaRound8AppIcon_Previews: PreviewProvider {
    static var previews: some View {
        let candidates: [(String, AppIconCandidate)] = [
            ("Today · eye on slate", AppIconCandidate(symbol: "eye.fill", colors: [Color(red: 0.12, green: 0.14, blue: 0.18), Color(red: 0.12, green: 0.14, blue: 0.18)])),
            ("Eye · night blue", AppIconCandidate(symbol: "eye.fill", colors: [Color(red: 0.20, green: 0.33, blue: 0.75), Color(red: 0.06, green: 0.10, blue: 0.30)])),
            ("Candle · a vigil", AppIconCandidate(symbol: "flame.fill", colors: [Color(red: 0.16, green: 0.12, blue: 0.22), Color(red: 0.05, green: 0.04, blue: 0.08)], symbolColor: Color(red: 1.0, green: 0.72, blue: 0.30))),
            ("Awake cup · warm", AppIconCandidate(symbol: "cup.and.heat.waves.fill", colors: [Color(red: 0.98, green: 0.62, blue: 0.25), Color(red: 0.80, green: 0.30, blue: 0.12)])),
            ("Eye · light", AppIconCandidate(symbol: "eye", colors: [Color(white: 0.99), Color(white: 0.86)], symbolColor: Color(red: 0.12, green: 0.30, blue: 0.80))),
        ]
        return VStack(alignment: .leading, spacing: 20) {
            Text("Round 8 · App icon candidates").font(.title2.weight(.semibold))
            HStack(alignment: .top, spacing: 28) {
                ForEach(candidates.indices, id: \.self) { index in
                    VStack(spacing: 10) {
                        candidates[index].1
                        Text(candidates[index].0).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(32)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}
// MARK: - Round 9 · Expanded thread list

private struct IdeaThread: Identifiable {
    enum Kind { case waiting, working, uncorroborated, unknown }
    let id = UUID()
    let kind: Kind
    let title: String
    let project: String
    let reason: String
    let age: String

    var symbol: String {
        switch kind {
        case .waiting: return "exclamationmark.circle.fill"
        case .working: return "bolt.fill"
        case .uncorroborated: return "bolt.slash"
        case .unknown: return "questionmark.circle"
        }
    }

    var tint: Color { kind == .waiting ? .orange : .secondary }

    static let fixtures: [IdeaThread] = [
        IdeaThread(kind: .waiting, title: "Approve migration for usage cadence settings", project: "vigil", reason: "1 approval", age: "3m"),
        IdeaThread(kind: .waiting, title: "Answer the plan question about export", project: "t3-tools", reason: "Needs your reply", age: "12m"),
        IdeaThread(kind: .working, title: "Polish the 1.0 panel layout", project: "vigil", reason: "Running", age: "14m"),
        IdeaThread(kind: .uncorroborated, title: "Investigate outside-click dismissal on macOS 27 with a very long title", project: "vigil", reason: "No session status", age: "1h 12m"),
        IdeaThread(kind: .unknown, title: "Refactor skill loader", project: "agent-instructions", reason: "Unrecognised state: paused", age: "5m"),
    ]
}

private struct IdeaThreadList: View {
    let style: CalmStyle.Threads

    var body: some View {
        VStack(alignment: .leading, spacing: style == .oneLine ? 2 : 4) {
            switch style {
            case .collapsed: EmptyView()
            case .oneLine: ForEach(IdeaThread.fixtures) { oneLine($0) }
            case .twoLine: ForEach(IdeaThread.fixtures) { twoLine($0) }
            case .grouped:
                group("Needs you", IdeaThread.fixtures.filter { $0.kind == .waiting })
                group("Working", IdeaThread.fixtures.filter { $0.kind == .working || $0.kind == .uncorroborated })
                group("Unknown", IdeaThread.fixtures.filter { $0.kind == .unknown })
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    private func glyph(_ thread: IdeaThread) -> some View {
        Image(systemName: thread.symbol)
            .font(.callout)
            .foregroundStyle(thread.tint)
            .frame(width: 20)
    }

    private func oneLine(_ thread: IdeaThread) -> some View {
        HStack(spacing: 8) {
            glyph(thread)
            Text(thread.title).font(.callout).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 6)
            Text("\(thread.project) · \(thread.age)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(hover(thread))
    }

    private func twoLine(_ thread: IdeaThread) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            glyph(thread)
            VStack(alignment: .leading, spacing: 1) {
                Text(thread.title).font(.body).lineLimit(1).truncationMode(.tail)
                Text("\(thread.project) · \(thread.reason) · \(thread.age)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(hover(thread))
    }

    @ViewBuilder
    private func group(_ title: String, _ threads: [IdeaThread]) -> some View {
        if !threads.isEmpty {
            Text("\(title) · \(threads.count)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.top, 6)
            ForEach(threads) { thread in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    glyph(thread)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(thread.title).font(.callout).lineLimit(1).truncationMode(.tail)
                        Text("\(thread.reason) · \(thread.project)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Text(thread.age).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
            }
        }
    }

    /// The first waiting row shows the hover fill, to judge it in context.
    private func hover(_ thread: IdeaThread) -> some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color.primary.opacity(thread.id == IdeaThread.fixtures[0].id ? 0.05 : 0))
    }
}

extension Idea {
    static var threadsPanel: Content {
        var content = round7
        content.headline = "2 threads need you"
        content.headlineDetail = "2 working · 1 unknown"
        content.accounts = [round7.accounts[0], round7.accounts[2]]
        return content
    }

    static func threads(_ threads: CalmStyle.Threads) -> CalmStyle {
        var style = r7(.blue75, .opus)
        style.threads = threads
        return style
    }
}

struct IdeaRound9Threads_Previews: PreviewProvider {
    static var previews: some View {
        IdeaBoard(title: "Round 9 · Expanded thread list (my drafts; Astra pending)", items: [
            ("T1 · One line: title … project · time", materialPanel(Idea.threadsPanel, Idea.threads(.oneLine), dark: false)),
            ("T2 · Two lines: title / project · reason · time", materialPanel(Idea.threadsPanel, Idea.threads(.twoLine), dark: false)),
            ("T3 · Grouped by state", materialPanel(Idea.threadsPanel, Idea.threads(.grouped), dark: false)),
            ("T2 · dark", materialPanel(Idea.threadsPanel, Idea.threads(.twoLine), dark: true)),
        ], perRow: 4)
    }
}
// MARK: - Round 9b · Astra thread rows + interactive expand lab

/// Astra G5 pick: ungrouped two-line rows. Title 13 pt medium; secondary 11 pt; trailing age
/// (waiting = "seen Nm", observed time); uncorroborated work = outlined diamond, words say so.
private struct AstraThreadRow: View {
    let thread: IdeaThread

    private var symbol: String {
        switch thread.kind {
        case .waiting: return "exclamationmark.circle.fill"
        case .working: return "bolt.fill"
        case .uncorroborated: return "diamond"
        case .unknown: return "questionmark.circle"
        }
    }

    private var secondary: String {
        switch thread.kind {
        case .waiting: return "\(thread.project) · \(thread.reason)"
        case .working: return "\(thread.project) · Working"
        case .uncorroborated: return "\(thread.project) · Working unconfirmed: session unavailable"
        case .unknown: return "\(thread.project) · Unknown: \(thread.reason.replacingOccurrences(of: "Unrecognised state: ", with: ""))"
        }
    }

    private var age: String? {
        switch thread.kind {
        case .waiting: return "seen \(thread.age)"
        case .working: return thread.age
        case .uncorroborated, .unknown: return nil
        }
    }

    var body: some View {
        // Same icon column as the headline (24 pt slot, 10 pt gap, 16 pt panel inset), so
        // glyphs and text line up down the panel.
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(thread.kind == .waiting ? Color.orange : Color.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(thread.title).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 8)
                    if let age {
                        Text(age).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Text(secondary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(height: 40)
        .padding(.horizontal, 16)
        .help("\(thread.title) — \(secondary)")
    }
}

/// Interactive: the headline toggles the list; compare Astra's clipped height reveal with a
/// fade + slide, with and without row stagger.
private struct ThreadLab: View {
    enum Reveal: String, CaseIterable, Identifiable {
        case clip = "Height reveal (Astra)"
        case fadeSlide = "Fade + slide"
        case stagger = "Stagger rows"
        var id: String { rawValue }
    }

    @State private var reveal: Reveal = .clip
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let rows = IdeaThread.fixtures
    private var listHeight: CGFloat { CGFloat(rows.count) * 40 + 8 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Thread list lab").font(.title2.weight(.semibold))
            Picker("Reveal", selection: $reveal) {
                ForEach(Reveal.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            VStack(spacing: 0) {
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 1.0)) { open.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.circle.fill").font(.title2.weight(.semibold)).foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("2 threads need you").font(.title2.weight(.semibold))
                            Text("2 working · 1 unknown · T3 updated 13:30").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                list
                Divider()
                HStack {
                    Text("Usage").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(16)
            }
            .frame(width: PanelView.width)
            .background(PopoverMaterial(dark: false))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
            Text("Click the headline. The real popover resizes with AppKit; this lab only shows the content motion.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(width: 520, height: 560, alignment: .top)
    }

    @ViewBuilder
    private var list: some View {
        switch reveal {
        case .clip:
            VStack(spacing: 0) { ForEach(rows) { AstraThreadRow(thread: $0) } }
                .padding(.bottom, 8)
                .frame(height: listHeight, alignment: .top)
                .frame(height: open ? listHeight : 0, alignment: .top)
                .clipped()
                .opacity(open ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: open)
        case .fadeSlide:
            if open {
                VStack(spacing: 0) { ForEach(rows) { AstraThreadRow(thread: $0) } }
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        case .stagger:
            if open {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        AstraThreadRow(thread: row)
                            .transition(.opacity.animation(reduceMotion ? nil : .easeOut(duration: 0.18).delay(Double(index) * 0.035)))
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }
}

struct IdeaThreadLab_Previews: PreviewProvider {
    static var previews: some View { ThreadLab() }
}

struct IdeaRound9bThreads_Previews: PreviewProvider {
    static var previews: some View {
        IdeaBoard(title: "Round 9b · Astra thread rows (40 pt, two lines) — light and dark", items: [
            ("Light", AnyView(threadCard(dark: false))),
            ("Dark", AnyView(threadCard(dark: true))),
        ])
    }

    @MainActor
    static func threadCard(dark: Bool) -> some View {
        VStack(spacing: 0) { ForEach(IdeaThread.fixtures) { AstraThreadRow(thread: $0) } }
            .padding(.vertical, 8)
            .frame(width: PanelView.width)
            .background(PopoverMaterial(dark: dark))
            .environment(\.colorScheme, dark ? .dark : .light)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
    }
}
// MARK: - Round 10 · No-eye glyphs, readouts that name account + window, awake line, flame icon

/// Placeholder provider marks (real logos would be template image assets).
private struct ProviderMark: View {
    enum Provider { case codex, claude }
    let provider: Provider
    var size: CGFloat = 12

    var body: some View {
        Image(systemName: provider == .codex ? "hexagon.fill" : "asterisk")
            .font(.system(size: size, weight: .bold))
    }
}

private struct Glyphs10 {
    let name: String
    /// waiting, working, unknown, idle
    let symbols: [String]

    static let sets = [
        Glyphs10(name: "A · Circles", symbols: ["exclamationmark.circle.fill", "bolt.circle.fill", "questionmark.circle", "circle"]),
        Glyphs10(name: "B · Flame brand", symbols: ["exclamationmark.circle.fill", "flame.fill", "questionmark.circle", "flame"]),
        Glyphs10(name: "C · Sleep-aware", symbols: ["exclamationmark.circle.fill", "bolt.fill", "questionmark.diamond", "moon.zzz"]),
    ]
}

private enum Readout10: String, CaseIterable, Identifiable {
    case pinned = "R1 · Pinned window: mark + label + %"
    case twoLine = "R2 · One account, both windows (two tiny lines)"
    case worst = "R3 · Tightest limit across accounts (mark + window + %)"
    case pair = "R4 · Codex + Claude side by side"
    case withThreads = "R5 · R3 + waiting count"
    var id: String { rawValue }
}

private struct ReadoutItem: View {
    let readout: Readout10
    let glyph: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: glyph)
            switch readout {
            case .pinned:
                ProviderMark(provider: .codex)
                Text("5h 42%").monospacedDigit()
            case .twoLine:
                ProviderMark(provider: .codex)
                VStack(alignment: .leading, spacing: -1) {
                    Text("5h 42%")
                    Text("wk 72%")
                }
                .font(.system(size: 9, weight: .semibold).monospacedDigit())
            case .worst:
                ProviderMark(provider: .claude)
                Text("5h 93%").monospacedDigit()
            case .pair:
                ProviderMark(provider: .codex)
                Text("42%").monospacedDigit()
                ProviderMark(provider: .claude)
                Text("93%").monospacedDigit()
            case .withThreads:
                ProviderMark(provider: .claude)
                Text("5h 93%").monospacedDigit()
                Text("· 1!").monospacedDigit()
            }
        }
    }
}

struct IdeaRound10MenuBar_Previews: PreviewProvider {
    static let states = ["Waiting", "Working", "Unknown", "Idle"]

    static var previews: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Round 10 · Menu bar without eyes").font(.title2.weight(.semibold))
            Text("Glyph sets (waiting / working / unknown / idle)").font(.headline).foregroundStyle(.secondary)
            ForEach(Glyphs10.sets, id: \.name) { set in
                HStack(spacing: 18) {
                    Text(set.name).font(.callout.weight(.semibold)).frame(width: 120, alignment: .leading)
                    ForEach(0..<4, id: \.self) { index in
                        VStack(spacing: 3) {
                            HStack(spacing: 8) {
                                Image(systemName: set.symbols[index]).frame(width: 36, height: 22).background(Color(white: 0.93)).foregroundStyle(.black)
                                Image(systemName: set.symbols[index]).frame(width: 36, height: 22).background(Color(white: 0.16)).foregroundStyle(.white)
                            }
                            .font(.system(size: 14, weight: .medium))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            Text(states[index]).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Text("Readouts that say which account and which window (placeholder marks: ⬢ Codex, ✱ Claude)").font(.headline).foregroundStyle(.secondary)
            ForEach(Readout10.allCases) { readout in
                HStack(spacing: 14) {
                    Text(readout.rawValue).font(.callout.weight(.semibold)).frame(width: 330, alignment: .leading)
                    MenuBarStrip(dark: false) { ReadoutItem(readout: readout, glyph: "exclamationmark.circle.fill") }
                    MenuBarStrip(dark: true) { ReadoutItem(readout: readout, glyph: "bolt.circle.fill") }
                }
            }
            Text("Tooltip always spells it out, e.g. “claude · 5-hour window · 93% used · resets in 59m”.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(32)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

/// Awake-line treatments under the headline.
private struct AwakeLine10: View {
    enum Kind: String, CaseIterable, Identifiable {
        case today = "Today · accent text + cup"
        case quiet = "Quiet · secondary text, accent chevron"
        case pill = "Pill · neutral capsule button"
        case sunMoon = "Sun / moon · no cup"
        case textOnly = "Text only · no icon"
        var id: String { rawValue }
    }

    let kind: Kind
    let holding: Bool

    private var text: String { holding ? "Mac awake · 2 working" : "May sleep · no agents working" }

    var body: some View {
        switch kind {
        case .today:
            label(icon: holding ? "cup.and.heat.waves.fill" : "moon.zzz", color: holding ? .accentColor : .secondary, chevron: holding ? .accentColor : .secondary)
        case .quiet:
            label(icon: holding ? "cup.and.heat.waves" : "moon.zzz", color: .secondary, chevron: .accentColor)
        case .pill:
            label(icon: holding ? "cup.and.heat.waves.fill" : "moon.zzz", color: .primary, chevron: .secondary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
        case .sunMoon:
            label(icon: holding ? "sun.max.fill" : "moon.fill", color: .secondary, chevron: .secondary, iconColor: holding ? .orange : .secondary)
        case .textOnly:
            HStack(spacing: 4) {
                Text(text).foregroundStyle(.secondary)
                Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .font(.callout)
        }
    }

    private func label(icon: String, color: Color, chevron: Color, iconColor: Color? = nil) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(iconColor ?? color)
            Text(text).foregroundStyle(color)
            Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(chevron)
        }
        .font(.callout)
    }
}

struct IdeaRound10Awake_Previews: PreviewProvider {
    static var previews: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Round 10 · Awake line under the headline (holding / not holding)").font(.title2.weight(.semibold))
            ForEach(AwakeLine10.Kind.allCases) { kind in
                HStack(spacing: 24) {
                    Text(kind.rawValue).font(.callout.weight(.semibold)).frame(width: 280, alignment: .leading)
                    ForEach([true, false], id: \.self) { holding in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.circle.fill").font(.title2.weight(.semibold)).foregroundStyle(.orange)
                                Text("1 thread needs you").font(.title2.weight(.semibold))
                            }
                            Text("2 working · 1 unknown · T3 updated 13:40").font(.callout).foregroundStyle(.secondary).padding(.leading, 34)
                            AwakeLine10(kind: kind, holding: holding).padding(.leading, 34)
                        }
                        .padding(14)
                        .frame(width: 360, alignment: .leading)
                        .background(PopoverMaterial(dark: false))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
        }
        .padding(32)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

struct IdeaRound10Icon_Previews: PreviewProvider {
    static var previews: some View {
        let dark: [(String, AppIconCandidate)] = [
            ("Dark · amber flame", AppIconCandidate(symbol: "flame.fill", colors: [Color(red: 0.16, green: 0.12, blue: 0.22), Color(red: 0.05, green: 0.04, blue: 0.08)], symbolColor: Color(red: 1.0, green: 0.72, blue: 0.30))),
            ("Dark · night blue", AppIconCandidate(symbol: "flame.fill", colors: [Color(red: 0.14, green: 0.20, blue: 0.45), Color(red: 0.04, green: 0.06, blue: 0.16)], symbolColor: Color(red: 1.0, green: 0.74, blue: 0.34))),
            ("Dark · ember", AppIconCandidate(symbol: "flame.fill", colors: [Color(red: 0.22, green: 0.10, blue: 0.08), Color(red: 0.07, green: 0.03, blue: 0.03)], symbolColor: Color(red: 1.0, green: 0.55, blue: 0.22))),
        ]
        let light: [(String, AppIconCandidate)] = [
            ("Light · white, amber flame", AppIconCandidate(symbol: "flame.fill", colors: [Color(white: 1.0), Color(white: 0.90)], symbolColor: Color(red: 0.98, green: 0.58, blue: 0.16))),
            ("Light · cream", AppIconCandidate(symbol: "flame.fill", colors: [Color(red: 1.0, green: 0.97, blue: 0.90), Color(red: 0.96, green: 0.88, blue: 0.74)], symbolColor: Color(red: 0.93, green: 0.45, blue: 0.12))),
            ("Light · pale blue", AppIconCandidate(symbol: "flame.fill", colors: [Color(red: 0.93, green: 0.96, blue: 1.0), Color(red: 0.80, green: 0.87, blue: 0.97)], symbolColor: Color(red: 0.98, green: 0.58, blue: 0.16))),
        ]
        return VStack(alignment: .leading, spacing: 22) {
            Text("Round 10 · Flame app icon, dark and light").font(.title2.weight(.semibold))
            ForEach([dark, light].indices, id: \.self) { row in
                HStack(alignment: .top, spacing: 28) {
                    ForEach(([dark, light][row]).indices, id: \.self) { index in
                        VStack(spacing: 10) {
                            [dark, light][row][index].1
                            Text([dark, light][row][index].0).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Text("Mock uses the SF flame; the real icon would be original artwork on a 1024 px master.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(32)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}
// MARK: - Round 11 · Converged candidates (G6 Astra + Opus)

/// Original generic provider marks (not the real logos): a hexagon knot for Codex, a
/// six-point spark for Claude. Template-style, drawn with SwiftUI shapes.
private struct OriginalMark: View {
    let claude: Bool
    var size: CGFloat = 12

    var body: some View {
        if claude {
            ZStack {
                ForEach(0..<3, id: \.self) { index in
                    Capsule().frame(width: size * 0.2, height: size).rotationEffect(.degrees(Double(index) * 60))
                }
            }
            .frame(width: size, height: size)
        } else {
            ZStack {
                Image(systemName: "hexagon").font(.system(size: size, weight: .bold))
                Circle().frame(width: size * 0.3, height: size * 0.3)
            }
            .frame(width: size, height: size)
        }
    }
}

private struct Readout11: View {
    var glyph: String
    var glyphBadge: String?
    var claude = false
    var tag: String?
    var window = "5h"
    var value = "97%"
    var dimmed = false
    var plain: String?

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 1) {
                Image(systemName: glyph)
                if let glyphBadge { Text(glyphBadge).font(.system(size: 10, weight: .bold)) }
            }
            if let plain {
                Text(plain).monospacedDigit()
            } else {
                HStack(spacing: 1) {
                    OriginalMark(claude: claude)
                    if let tag { Text(tag).font(.system(size: 9, weight: .bold)).baselineOffset(-3) }
                }
                Text(window).opacity(0.6)
                Text(value).monospacedDigit()
            }
        }
        .opacity(dimmed ? 0.5 : 1)
    }
}

struct IdeaRound11MenuBar_Previews: PreviewProvider {
    static var previews: some View {
        let glyphRows: [(String, [String], [Double])] = [
            ("Opus · flame brand", ["exclamationmark.circle.fill", "flame.fill", "flame", "flame"], [1, 1, 0.5, 1]),
            ("Astra · hybrid", ["exclamationmark.circle.fill", "bolt.fill", "questionmark.circle", "flame"], [1, 1, 1, 1]),
        ]
        let readouts: [(String, Readout11)] = [
            ("Pinned · codex2 · 5-hour", Readout11(glyph: "flame.fill", tag: "2", window: "5h", value: "97%")),
            ("Tightest (auto) · Claude 5-hour, 1 waiting", Readout11(glyph: "exclamationmark.circle.fill", claude: true, window: "5h", value: "93%")),
            ("Tightest · 2 waiting → “!2”", Readout11(glyph: "exclamationmark.circle.fill", glyphBadge: "2", claude: true, window: "5h", value: "93%")),
            ("Weekly as “7d”", Readout11(glyph: "flame.fill", tag: "1", window: "7d", value: "72%")),
            ("Weekly as “wk”", Readout11(glyph: "flame.fill", tag: "1", window: "wk", value: "72%")),
            ("Stale · last value at 50%", Readout11(glyph: "flame", tag: "1", window: "5h", value: "42%", dimmed: true)),
            ("Unavailable", Readout11(glyph: "flame", claude: true, window: "5h", value: "—")),
            ("Plain-text fallback (no marks)", Readout11(glyph: "flame.fill", plain: "codex2 5h 97%")),
        ]
        return VStack(alignment: .leading, spacing: 20) {
            Text("Round 11 · Menu bar, converged").font(.title2.weight(.semibold))
            Text("Glyphs: waiting / working / unknown / idle").font(.headline).foregroundStyle(.secondary)
            ForEach(glyphRows.indices, id: \.self) { row in
                HStack(spacing: 16) {
                    Text(glyphRows[row].0).font(.callout.weight(.semibold)).frame(width: 160, alignment: .leading)
                    ForEach(0..<4, id: \.self) { index in
                        HStack(spacing: 6) {
                            Image(systemName: glyphRows[row].1[index]).opacity(glyphRows[row].2[index]).frame(width: 34, height: 22).background(Color(white: 0.93)).foregroundStyle(.black)
                            Image(systemName: glyphRows[row].1[index]).opacity(glyphRows[row].2[index]).frame(width: 34, height: 22).background(Color(white: 0.16)).foregroundStyle(.white)
                        }
                        .font(.system(size: 14, weight: .medium))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
            Text("Readout: [glyph] [mark][account tag] [window] [%] · original marks (⬡ Codex, ✳︎ Claude), monochrome").font(.headline).foregroundStyle(.secondary)
            ForEach(readouts.indices, id: \.self) { index in
                HStack(spacing: 14) {
                    Text(readouts[index].0).font(.callout.weight(.semibold)).frame(width: 280, alignment: .leading)
                    MenuBarStrip(dark: false) { readouts[index].1 }
                    MenuBarStrip(dark: true) { readouts[index].1 }
                }
            }
        }
        .padding(32)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

struct IdeaRound11Panel_Previews: PreviewProvider {
    static func awake(_ icon: String?, _ text: String, tertiary: Bool = false) -> some View {
        HStack(spacing: 5) {
            if let icon { Image(systemName: icon) }
            Text(text)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .font(.callout)
        .foregroundStyle(tertiary ? .tertiary : .secondary)
    }

    static func block(_ line: some View, hover: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill").font(.title2.weight(.semibold)).foregroundStyle(.orange)
                Text("1 thread needs you").font(.title2.weight(.semibold))
            }
            Text("2 working · 1 unknown · T3 updated 13:45").font(.callout).foregroundStyle(.secondary).padding(.leading, 34)
            line
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(hover ? 0.05 : 0)))
                .padding(.leading, 28)
        }
        .padding(14)
        .frame(width: 330, alignment: .leading)
        .background(PopoverMaterial(dark: false))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    static func account(_ title: String, _ detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.body.weight(.semibold))
            if let detail { Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
            Spacer()
        }
        .padding(12)
        .frame(width: 330)
        .background(PopoverMaterial(dark: false))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    static var previews: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Round 11 · Awake line and account labels").font(.title2.weight(.semibold))
            Text("Awake line (no blue; fill on hover)").font(.headline).foregroundStyle(.secondary)
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Astra · text only").font(.callout.weight(.semibold))
                    block(awake(nil, "Keeping Mac awake · 2 working"))
                    block(awake(nil, "Keeping Mac awake · manually"), hover: true)
                    block(awake(nil, "Sleep allowed"))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Opus · quiet + cup (steam = holding)").font(.callout.weight(.semibold))
                    block(awake("cup.and.heat.waves", "Keeping Mac awake"))
                    block(awake("cup.and.heat.waves", "Keeping Mac awake · until you stop"), hover: true)
                    block(awake("cup.and.saucer", "Mac can sleep", tertiary: true))
                }
            }
            Text("Account labels").font(.headline).foregroundStyle(.secondary)
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Today · name + email").font(.callout.weight(.semibold))
                    account("codex2", "work@example.com")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Nickname + menu bar tag").font(.callout.weight(.semibold))
                    account("Codex · Work", "tag 2")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Folder name only (no email)").font(.callout.weight(.semibold))
                    account("codex2", nil)
                }
            }
        }
        .padding(32)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}
// MARK: - Round 12 · Configurable, conditional menu bar readout

extension Idea {
    static let menuBarMenu: [MenuEntry] = [
        .header("Menu bar"),
        .check("Status only", false),
        .check("Status + usage", true),
        .item("Usage items", "3 selected"),
        .item("Show usage", "When ≥ 75%"),
        .item("Labels", "Marks + tags"),
        .item("Waiting count", "When 2+"),
    ]

    static let usageItemsMenu: [MenuEntry] = [
        .header("Codex · Personal (1)"),
        .check("5-hour", false),
        .check("Weekly", false),
        .header("Codex · Work (2)"),
        .check("5-hour", true),
        .check("Weekly", false),
        .header("Claude"),
        .check("5-hour", false),
        .check("Weekly", false),
        .check("Opus weekly", false),
        .header("Combined"),
        .check("Tightest of Codex (1 + 2)", true),
        .check("Tightest of Claude", true),
    ]

    static let showUsageMenu: [MenuEntry] = [
        .check("Always", false),
        .check("When ≥ 50%", false),
        .check("When ≥ 75%", true),
        .check("When ≥ 90%", false),
        .check("Only when stale or failing", false),
    ]
}

struct IdeaRound12MenuBar_Previews: PreviewProvider {
    static var previews: some View {
        let states: [(String, AnyView)] = [
            ("All selected items under 75% → status only", AnyView(Image(systemName: "bolt.fill"))),
            ("Codex tightest crosses 75% → it appears", AnyView(HStack(spacing: 4) { Image(systemName: "bolt.fill"); OriginalMark(claude: false); Text("2").font(.system(size: 9, weight: .bold)).baselineOffset(-3); Text("5h").opacity(0.6); Text("81%").monospacedDigit() })),
            ("Two items over 75%", AnyView(HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle.fill")
                HStack(spacing: 4) { OriginalMark(claude: false); Text("2").font(.system(size: 9, weight: .bold)).baselineOffset(-3); Text("5h").opacity(0.6); Text("81%").monospacedDigit() }
                HStack(spacing: 4) { OriginalMark(claude: true); Text("wk").opacity(0.6); Text("92%").monospacedDigit() }
            })),
            ("Idle, nothing over 75%", AnyView(Image(systemName: "flame"))),
        ]
        return VStack(alignment: .leading, spacing: 20) {
            Text("Round 12 · Menu bar readout: off by default, configurable, conditional").font(.title2.weight(.semibold))
            Text("⚙ › Menu bar › Usage items (any mix, incl. “tightest of …”) and Show usage (condition)").font(.headline).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                MenuMock(entries: Idea.menuBarMenu, width: 240)
                MenuMock(entries: Idea.usageItemsMenu, width: 240).padding(.top, 50)
                MenuMock(entries: Idea.showUsageMenu, width: 230).padding(.top, 74)
            }
            Text("What the menu bar shows with that setup (glyphs: ! waiting, bolt working, ? unknown, flame idle)").font(.headline).foregroundStyle(.secondary)
            ForEach(states.indices, id: \.self) { index in
                HStack(spacing: 14) {
                    Text(states[index].0).font(.callout.weight(.semibold)).frame(width: 300, alignment: .leading)
                    MenuBarStrip(dark: false) { states[index].1 }
                    MenuBarStrip(dark: true) { states[index].1 }
                }
            }
            Text("Each item keeps a fixed slot while shown; the item width changes only when an item appears or disappears. Tooltip lists every item in full.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(32)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}
// MARK: - Round 13 · Empty, first-launch, error and stale states; right-click menu; rename alert

/// A compact final-style panel for state mocks: header, headline block, awake line, usage.
private struct StatePanel<Headline: View, Usage: View>: View {
    var awake: String = "Keeping Mac awake"
    var awakeFailure = false
    @ViewBuilder let headline: Headline
    @ViewBuilder let usage: Usage

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Vigil").font(.headline)
                Spacer()
                Image(systemName: "gearshape")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            VStack(alignment: .leading, spacing: 3) {
                headline
                HStack(spacing: 5) {
                    if awakeFailure { Image(systemName: "exclamationmark.triangle.fill") }
                    Text(awake)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .font(.callout)
                .foregroundStyle(awakeFailure ? Color.red : Color.secondary)
                .padding(.leading, 34)
            }
            .padding(.horizontal, 16).padding(.bottom, 12)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Usage").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Label("Refresh", systemImage: "arrow.clockwise").font(.callout).foregroundStyle(Color.accentColor)
                }
                usage
            }
            .padding(16)
        }
        .frame(width: PanelView.width)
        .background(PopoverMaterial(dark: false))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
    }
}

private struct StateHeadline: View {
    let symbol: String
    let color: Color
    let title: String
    var detail: String?
    var chevron = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.title2.weight(.semibold)).foregroundStyle(color).frame(width: 24)
                Text(title).font(.title2.weight(.semibold))
                Spacer()
                if chevron { Image(systemName: "chevron.right").font(.callout.weight(.semibold)).foregroundStyle(.secondary) }
            }
            if let detail { Text(detail).font(.callout).foregroundStyle(.secondary).padding(.leading, 34) }
        }
    }
}

private struct StateUsageRow: View {
    let label: String
    let percent: Double
    var reset = "Resets in 2h 13m"
    var dimmed = false
    var stale: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label)
                Text("·").foregroundStyle(.tertiary)
                Text(reset).font(.callout).foregroundStyle(.secondary)
                if let stale {
                    Label("stale · \(stale)", systemImage: "clock.badge.exclamationmark").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(Int(percent))%").font(.title3.weight(.semibold).monospacedDigit())
                Text("used").font(.callout).foregroundStyle(.secondary)
            }
            PaletteBar(window: PreviewFixtures.window(300, percent, resetsIn: 3_600), color: percent >= 90 ? .red : percent >= 75 ? .orange : .blue)
        }
        .opacity(dimmed ? 0.55 : 1)
    }
}

private struct AccountTitle: View {
    let name: String
    var body: some View { Text(name).font(.body.weight(.semibold)) }
}

private struct InlineNote: View {
    let symbol: String
    let text: String
    var color: Color = .secondary
    var action: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).foregroundStyle(color == .secondary ? Color.secondary : Color.primary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            if let action { Button(action) {}.controlSize(.small) }
        }
        .font(.callout)
    }
}

struct IdeaRound13Empty_Previews: PreviewProvider {
    static var previews: some View {
        IdeaBoard(title: "Round 13 · First launch and empty states (inline, source-specific)", items: [
            ("No T3 found", AnyView(StatePanel(awake: "Sleep allowed") {
                StateHeadline(symbol: "questionmark.circle", color: .secondary, title: "T3 not found", detail: "Looked for ~/.t3/…/state.sqlite")
                HStack { Spacer().frame(width: 34); Button("Check Again") {}.controlSize(.small) }
            } usage: {
                AccountTitle(name: "codex")
                StateUsageRow(label: "5 hours", percent: 42)
            })),
            ("No usage accounts", AnyView(StatePanel {
                StateHeadline(symbol: "bolt.fill", color: .secondary, title: "2 threads working", detail: "T3 updated 13:55")
            } usage: {
                InlineNote(symbol: "info.circle", text: "No Codex or Claude usage found. Vigil reads usage locally from codex and Claude Code when they are installed.")
            })),
            ("Nothing set up yet", AnyView(StatePanel(awake: "Sleep allowed") {
                StateHeadline(symbol: "flame", color: .secondary, title: "Getting started")
                VStack(alignment: .leading, spacing: 4) {
                    Label("T3 · not found", systemImage: "circle").foregroundStyle(.secondary)
                    Label("Codex · not found", systemImage: "circle").foregroundStyle(.secondary)
                    Label("Claude Code · not found", systemImage: "circle").foregroundStyle(.secondary)
                    Text("Vigil only reads these sources; it never changes them.").font(.caption).foregroundStyle(.tertiary)
                }
                .font(.callout)
                .padding(.leading, 34)
            } usage: {
                InlineNote(symbol: "info.circle", text: "Usage appears once codex or Claude Code is set up.")
            })),
            ("No active threads (healthy)", AnyView(StatePanel(awake: "Sleep allowed") {
                StateHeadline(symbol: "flame", color: .secondary, title: "All quiet", detail: "No active threads · T3 updated 13:55")
            } usage: {
                AccountTitle(name: "codex")
                StateUsageRow(label: "5 hours", percent: 42)
            })),
        ], perRow: 4)
    }
}

struct IdeaRound13Errors_Previews: PreviewProvider {
    static var previews: some View {
        IdeaBoard(title: "Round 13 · Errors and stale (red = real failure; stale = gray)", items: [
            ("T3 read failing", AnyView(StatePanel(awake: "Keeping Mac awake · tracking lost, 9m left") {
                StateHeadline(symbol: "exclamationmark.triangle.fill", color: .red, title: "Can’t read T3", detail: "database is locked · last good 13:52", chevron: true)
            } usage: {
                AccountTitle(name: "codex")
                StateUsageRow(label: "5 hours", percent: 42)
            })),
            ("Account refresh failed", AnyView(StatePanel {
                StateHeadline(symbol: "bolt.fill", color: .secondary, title: "2 threads working", detail: "T3 updated 13:55")
            } usage: {
                AccountTitle(name: "Codex · Work")
                StateUsageRow(label: "5 hours", percent: 63, dimmed: true, stale: "14m")
                InlineNote(symbol: "exclamationmark.triangle.fill", text: "Couldn’t refresh · timed out", color: .red, action: "Retry")
            })),
            ("Stale only (no failure)", AnyView(StatePanel {
                StateHeadline(symbol: "bolt.fill", color: .secondary, title: "2 threads working", detail: "T3 updated 13:55")
            } usage: {
                AccountTitle(name: "claude")
                StateUsageRow(label: "5 hours", percent: 8, stale: "12m")
                InlineNote(symbol: "clock", text: "Updated 12m ago · refreshing on open")
            })),
            ("Can’t keep the Mac awake", AnyView(StatePanel(awake: "Couldn’t keep Mac awake", awakeFailure: true) {
                StateHeadline(symbol: "bolt.fill", color: .secondary, title: "2 threads working", detail: "T3 updated 13:55")
            } usage: {
                AccountTitle(name: "codex")
                StateUsageRow(label: "5 hours", percent: 42)
            })),
            ("Claude paused", AnyView(StatePanel {
                StateHeadline(symbol: "bolt.fill", color: .secondary, title: "2 threads working", detail: "T3 updated 13:55")
            } usage: {
                AccountTitle(name: "claude")
                StateUsageRow(label: "5 hours", percent: 8, dimmed: true)
                InlineNote(symbol: "pause.circle", text: "Paused after unexpected activity", action: "Retry Claude")
            })),
        ], perRow: 5)
    }
}

/// A drawn NSAlert-style rename sheet.
private struct RenameAlertMock: View {
    var body: some View {
        VStack(spacing: 12) {
            AppIconCandidate(symbol: "flame.fill", colors: [Color(white: 1.0), Color(white: 0.90)], symbolColor: Color(red: 0.98, green: 0.58, blue: 0.16))
                .scaleEffect(0.5).frame(width: 64, height: 64)
            Text("Rename “codex2”").font(.headline)
            Text("Shown in Vigil’s panel and, with its tag, in the menu bar.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Text("Work")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 2))
            HStack {
                Text("Reset").foregroundStyle(.secondary)
                Spacer()
                Text("Cancel").padding(.horizontal, 12).padding(.vertical, 4).background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
                Text("Rename").foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 4).background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor))
            }
            .font(.callout)
        }
        .padding(20)
        .frame(width: 260)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
    }
}

extension Idea {
    static let rightClickMenu: [MenuEntry] = [
        .item("Keep awake", "Automatic"),
        .action("Refresh usage", "⌘R"),
        .item("Settings", ""),
        .action("Quit Vigil", "⌘Q"),
    ]
    static let rightClickKeepAwake: [MenuEntry] = [
        .check("Automatic", true),
        .check("Until I dismiss", false),
        .check("For 1 hour", false),
        .item("When agents stop", "Default · 5 min"),
    ]
    static let accountsMenu: [MenuEntry] = [
        .header("Accounts"),
        .action("Rename “codex”…", "Personal"),
        .action("Rename “codex2”…", "Work"),
        .action("Rename “claude”…", ""),
    ]
}

struct IdeaRound13Menus_Previews: PreviewProvider {
    static var previews: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Round 13 · Right-click menu and renaming").font(.title2.weight(.semibold))
            HStack(alignment: .top, spacing: 40) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Right-click the menu bar icon").font(.headline).foregroundStyle(.secondary)
                    MenuBarStrip(dark: false) { Image(systemName: "bolt.fill") }
                    HStack(alignment: .top, spacing: 8) {
                        MenuMock(entries: Idea.rightClickMenu, width: 220)
                        MenuMock(entries: Idea.rightClickKeepAwake, width: 250)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("⚙ › Accounts › Rename… → native alert").font(.headline).foregroundStyle(.secondary)
                    HStack(alignment: .top, spacing: 16) {
                        MenuMock(entries: Idea.accountsMenu, width: 240)
                        RenameAlertMock()
                    }
                }
            }
        }
        .padding(32)
        .fixedSize()
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}
// MARK: - Round 14 · Interactive full panel (everything decided so far)

/// A clickable prototype: real SwiftUI menus (awake line, gear), the thread list height reveal,
/// Refresh value motion, hover fills and the low battery leaf. Static data; nothing is wired to
/// stores, T3, probes or power assertions.
private struct FullPanelPrototype: View {
    @State private var showsThreads: Bool

    init(startsExpanded: Bool = false) {
        _showsThreads = State(initialValue: startsExpanded)
    }
    @State private var step = 0
    @State private var hold = "Automatic"
    @State private var stopGrace = "Default · 5 min"
    @State private var afterStop = 5
    @State private var cutoff = 20
    @State private var lowBattery = "Below 30%"
    @State private var lowBatteryActive = false
    @State private var menuBar = "Status only"
    @State private var hoverHeadline = false
    @State private var hoverRefresh = false
    @State private var hoverModels = false
    @State private var showsModels = false
    @State private var modelLimits = "Automatic"
    /// This fixture's Claude account reports per-model limits (Max plan); Pro reports none.
    @State private var planHasModels = true

    private var modelMode: String {
        guard modelLimits == "Automatic" else { return modelLimits }
        return planHasModels ? "Full bars" : "Hidden"
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let sets: [[Double]] = [[42, 72, 63, 18, 8, 55], [47, 76, 71, 22, 31, 58], [12, 64, 88, 25, 93, 80]]
    private var values: [Double] { Self.sets[step % Self.sets.count] }
    private var motion: Animation? { reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 1.0) }

    private var awakeText: String {
        switch hold {
        case "Until I dismiss": return "Keeping Mac awake · until you stop"
        case "For 1 hour": return "Keeping Mac awake · 60m left"
        default: return "Keeping Mac awake"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            headline
            threads
            Divider().padding(.top, 2)
            usage
        }
        .frame(width: PanelView.width)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            Text("Vigil").font(.headline)
            if lowBatteryActive {
                Image(systemName: "leaf.fill").font(.caption).foregroundStyle(.green)
                    .help("Vigil low battery mode is on")
            }
            Spacer()
            Menu {
                Section("Keep awake") {
                    Picker("After agents stop", selection: $afterStop) {
                        ForEach([1, 5, 15, 30], id: \.self) { Text("\($0) min").tag($0) }
                    }
                    Picker("Tracking lost", selection: .constant(10)) {
                        ForEach([2, 10, 30], id: \.self) { Text("\($0) min").tag($0) }
                    }
                    Picker("Battery cutoff", selection: $cutoff) {
                        ForEach([5, 10, 20, 30, 50], id: \.self) { Text("\($0)%").tag($0) }
                    }
                    Menu("Low battery mode") {
                        Picker("Low battery mode", selection: $lowBattery) {
                            ForEach(["Off", "On battery", "Below 20%", "Below 30%", "Below 40%"], id: \.self) { Text($0).tag($0) }
                        }
                        .pickerStyle(.inline)
                        Menu("Custom") {
                            Picker("T3 polling", selection: .constant(10)) { ForEach([5, 10, 30, 60], id: \.self) { Text("\($0) s").tag($0) } }
                            Picker("Usage refresh", selection: .constant(15)) { ForEach([5, 15, 30, 60], id: \.self) { Text("\($0) min").tag($0) } }
                            Picker("Automatic grace cap", selection: .constant(1)) { ForEach([1, 2, 5], id: \.self) { Text("\($0) min").tag($0) } }
                            Button("Restore defaults") {}
                        }
                        Toggle("Preview: mode active", isOn: $lowBatteryActive)
                    }
                }
                Section("Refresh") {
                    Picker("T3 poll interval", selection: .constant(2)) { ForEach([1, 2, 5, 10], id: \.self) { Text("\($0) s").tag($0) } }
                    Picker("Usage refresh", selection: .constant(5)) { ForEach([5, 10, 15, 30], id: \.self) { Text("Every \($0) min").tag($0) } }
                }
                Section("Claude") {
                    Picker("Model limits", selection: $modelLimits) {
                        ForEach(["Automatic", "Hidden", "Text only", "Full bars"], id: \.self) { Text($0).tag($0) }
                    }
                    Toggle("Preview: plan reports model limits (Max)", isOn: $planHasModels)
                }
                Section("Menu bar") {
                    Picker("Menu bar", selection: $menuBar) {
                        Text("Status only").tag("Status only")
                        Text("Status + usage").tag("Status + usage")
                    }
                    Menu("Accounts") {
                        Button("Rename “codex”…") {}
                        Button("Rename “codex2”…") {}
                        Button("Rename “claude”…") {}
                    }
                }
                Divider()
                Button("Quit Vigil") {}.keyboardShortcut("q")
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: Headline + awake line

    private var headline: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                withAnimation(motion) { showsThreads.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill").font(.title2.weight(.semibold)).foregroundStyle(.orange).frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("2 threads need you").font(.title2.weight(.semibold))
                        Text("2 working · 1 unknown · T3 updated 14:05").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showsThreads ? 90 : 0))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hoverHeadline ? 0.05 : 0)).padding(.horizontal, -0))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in withAnimation(.easeOut(duration: 0.12)) { hoverHeadline = hovering } }

            Menu {
                Picker("Keep awake", selection: $hold) {
                    ForEach(["Automatic", "Until I dismiss", "For 1 hour"], id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.inline)
                Menu("When agents stop") {
                    Text("After the last working agent finishes or needs your reply. Applies once.")
                    Picker("When agents stop", selection: $stopGrace) {
                        ForEach(["Default · \(afterStop) min", "15 minutes", "30 minutes", "1 hour", "Don’t wait"], id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.inline)
                }
                Text("Manual holds ignore battery cutoff")
            } label: {
                HStack(spacing: 4) {
                    Text(awakeText)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            // `.borderlessButton` flattens a custom label on macOS (text turns primary, the
            // chevron jumps to the leading edge); `.button` + `.plain` keeps the label as drawn.
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.leading, 40)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    // MARK: Threads (clipped height reveal)

    private var threads: some View {
        let height = CGFloat(IdeaThread.fixtures.count) * 40 + 8
        return VStack(spacing: 0) { ForEach(IdeaThread.fixtures) { AstraThreadRow(thread: $0) } }
            .padding(.bottom, 8)
            .frame(height: height, alignment: .top)
            .frame(height: showsThreads ? height : 0, alignment: .top)
            .clipped()
            .opacity(showsThreads ? 1 : 0)
            .allowsHitTesting(showsThreads)
    }

    // MARK: Usage

    private var usage: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Usage").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button {
                    withAnimation(motion) { step += 1 }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").font(.callout)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hoverRefresh ? 0.08 : 0)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .onHover { hovering in withAnimation(.easeOut(duration: 0.12)) { hoverRefresh = hovering } }
            }
            account("Codex · Personal", [("5 hours", "Resets in 2h 13m", values[0], nil), ("Weekly", "Resets Mon 14:05", values[1], nil)])
            account("Codex · Work", [("5 hours", "Resets in 46m", values[2], "12m"), ("Weekly", "Resets Tue 15:05", values[3], nil)])
            VStack(alignment: .leading, spacing: 9) {
                account("claude", claudeWindows)
                if modelMode == "Text only" && planHasModels { modelDisclosure }
            }
        }
        .padding(16)
    }

    /// Claude's windows; Full bars appends the per-model weekly limits as ordinary rows.
    private var claudeWindows: [(String, String, Double, String?)] {
        var windows: [(String, String, Double, String?)] = [
            ("5 hours", "Resets in 3h 59m", values[4], nil),
            ("Weekly", "Resets Wed 14:05", values[5], nil),
        ]
        if modelMode == "Full bars" && planHasModels {
            windows.append(("Opus · weekly", "Resets Wed 14:05", 64, nil))
            windows.append(("Sonnet · weekly", "Resets Wed 14:05", 12, nil))
        }
        return windows
    }

    private var modelDisclosure: some View {
        VStack(alignment: .leading, spacing: 9) {
                Button {
                    withAnimation(motion) { showsModels.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.callout.weight(.semibold)).rotationEffect(.degrees(showsModels ? 90 : 0))
                        Text("Model limits · 2").font(.callout)
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hoverModels ? 0.05 : 0)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in withAnimation(.easeOut(duration: 0.12)) { hoverModels = hovering } }
                if showsModels {
                    Text("Opus · weekly 64% · Sonnet · weekly 12%").font(.callout).foregroundStyle(.secondary).padding(.leading, 18)
                        .transition(.opacity)
                }
        }
    }

    private func account(_ name: String, _ windows: [(String, String, Double, String?)]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(name).font(.body.weight(.semibold))
            ForEach(windows, id: \.0) { label, reset, percent, stale in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(label)
                        Text("·").foregroundStyle(.tertiary)
                        Text(reset).font(.callout).foregroundStyle(.secondary)
                        if let stale {
                            Label("stale · \(stale)", systemImage: "clock.badge.exclamationmark").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Text("\(Int(percent))%")
                            .font(.title3.weight(.semibold).monospacedDigit())
                            .contentTransition(.numericText(value: percent))
                        Text("used").font(.callout).foregroundStyle(.secondary)
                    }
                    PaletteBar(window: PreviewFixtures.window(300, percent, resetsIn: 3_600),
                               color: percent >= 90 ? .red : percent >= 75 ? .orange : .blue)
                }
            }
        }
    }
}

/// Hosts the prototype on the real popover material, light and dark side by side.
private struct FullPanelStage: View {
    var startsExpanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 32) {
            ForEach([false, true], id: \.self) { dark in
                VStack(alignment: .leading, spacing: 8) {
                    Text(dark ? "Dark" : "Light").font(.headline).foregroundStyle(.secondary)
                    VStack(spacing: 6) {
                        MenuBarStrip(dark: dark) { Image(systemName: "exclamationmark.circle.fill") }
                            .frame(width: PanelView.width)
                        FullPanelPrototype(startsExpanded: startsExpanded)
                            .background(PopoverMaterial(dark: dark))
                            .environment(\.colorScheme, dark ? .dark : .light)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
                            .shadow(color: .black.opacity(0.2), radius: 12, y: 5)
                    }
                }
            }
        }
        .padding(32)
        .frame(height: 980, alignment: .top)
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

struct IdeaFullPanel_Previews: PreviewProvider {
    static var previews: some View { FullPanelStage() }
}

struct IdeaFullPanelExpanded_Previews: PreviewProvider {
    static var previews: some View { FullPanelStage(startsExpanded: true) }
}
#endif
