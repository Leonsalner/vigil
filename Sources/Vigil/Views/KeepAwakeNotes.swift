import SwiftUI

/// 1.1 phase 2: an agent's pending sleep request, with Cancel, near the awake line.
struct AgentSleepRow: View {
    let store: ThreadStore
    @ObservedObject var releaseSleep: ReleaseSleepController

    /// "Sleep requested by agent · Fix tests · 0:12" or "Sleep when Fix tests finishes".
    static func text(_ phase: AgentSleepRule.Phase, now: Date) -> String? {
        switch phase {
        case .idle:
            return nil
        case .waiting(let request):
            return "Sleep when \(request.displayTitle) finishes"
        case .counting(let request, _, let endsAt):
            let left = AgentSleepRule.secondsLeft(endsAt, now: now)
            let clock = "\(left / 60):\(String(format: "%02d", left % 60))"
            let title = request.title.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
            return "Sleep requested by agent\(title) · \(clock)"
        }
    }

    @Environment(\.panelValueMotion) private var motion
    /// The last line shown, kept while the row rolls up.
    @State private var lastText: String?

    static let cancelURL = URL(string: "vigil-panel://cancel-agent-sleep")!

    /// "<text> · Cancel" with the text secondary and Cancel a link.
    static func line(_ text: String) -> AttributedString {
        var line = AttributedString("\(text) · ")
        line.foregroundColor = .secondary
        var cancel = AttributedString("Cancel")
        cancel.link = cancelURL
        return line + cancel
    }

    var body: some View {
        let phase = releaseSleep.agent.phase
        let now = if case .counting = phase { store.relativeTime.now } else { Date() }
        let text = Self.text(phase, now: now)
        // Always mounted so the reveal moves the panel edge both ways; the last line rolls up.
        // Cancel is an inline link at the end of the text, so it flows with a wrapped line.
        Text(Self.line(text ?? lastText ?? ""))
            .monospacedDigit()
            .lineLimit(2)
            .truncationMode(.middle)
            .font(.caption)
            .environment(\.openURL, OpenURLAction { url in
                guard url == Self.cancelURL else { return .systemAction }
                releaseSleep.cancelAgentSleep("panel")
                return .handled
            })
            .modifier(PanelRowReveal(progress: text == nil ? 0 : 1))
            // Visibility only: the countdown's tick never animates.
            .animation(motion ? PanelMotion.reveal : nil, value: text != nil)
            .allowsHitTesting(text != nil)
            .accessibilityHidden(text == nil)
            .onChange(of: text, initial: true) { _, new in if let new { lastText = new } }
    }
}

/// A few caption lines under the awake menu explaining why the Mac is still awake,
/// or that Vigil's sleep request was refused. Other apps' blockers are read only while
/// the panel is shown, every 5 s; nothing is stored.
struct KeepAwakeNotes: View {
    @ObservedObject var store: ThreadStore
    @ObservedObject var releaseSleep: ReleaseSleepController
    let panelShown: Bool
    var detailSelection: Binding<QuotaDetailSelection?> = .constant(nil)
    var readBlockers: () -> [String] = { AwakeBlockers.read() }
    @State private var blockers: [String] = []
    @Environment(\.panelValueMotion) private var motion

    struct Line: Equatable {
        let text: String
        let warning: Bool
        /// The other-apps line: one line that opens the full list.
        var blockers = false
        /// Stable for the blockers line, so a changed count never recreates its row or closes its list.
        var id: String { blockers ? "blockers" : text }
    }

    static let overdueBackgroundCommand = "Background command running for over 2 h — not keeping awake"

    static func lines(ended: EndedTimedHold?, decision: KeepAwakeDecision, blockers: [String],
                      sleepFailure: Int32?, overdueBackground: Bool = false, now: Date) -> [Line] {
        var lines: [Line] = []
        if overdueBackground {
            lines.append(Line(text: overdueBackgroundCommand, warning: false))
        }
        if let ended, decision.hold {
            lines.append(Line(text: ended.summary(decision: decision, now: now), warning: false))
        } else if !decision.hold, let text = AwakeBlockers.line(blockers) {
            lines.append(Line(text: text, warning: false, blockers: true))
        }
        if let sleepFailure {
            lines.append(Line(text: AwakeLine.sleepFailure(sleepFailure), warning: true))
        }
        return lines
    }

    var body: some View {
        let lines = Self.lines(ended: store.endedTimedHold, decision: store.keepAwakeDecision, blockers: blockers,
                               sleepFailure: releaseSleep.lastFailure,
                               overdueBackground: store.threads.contains(where: \.hasOverdueBackgroundCommand),
                               now: store.endedTimedHold == nil ? Date() : store.relativeTime.now)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines, id: \.id) { line in
                Group {
                    if line.blockers {
                        blockersRow
                    } else {
                        Text(line.text)
                            .font(.caption)
                            .foregroundStyle(line.warning ? Color.orange : Color.secondary)
                    }
                }
                .transition(.opacity)
            }
        }
        // Lines come and go with the panel's reveal rather than snapping its height (B47).
        .animation(motion ? PanelMotion.reveal : nil, value: lines)
        .task(id: panelShown) {
            guard panelShown else { blockers = []; return }
            while !Task.isCancelled {
                blockers = readBlockers()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// "Also keeping awake: Zoom +2" on one line; a click shows every app in a popup.
    private var blockersRow: some View {
        let parts = AwakeBlockers.lineParts(blockers)
        let presented = QuotaDetailSelection.presented(.awakeBlockers, selection: detailSelection)
        return Button { QuotaDetailSelection.open(.awakeBlockers, selection: detailSelection) } label: {
            HStack(spacing: 4) {
                Text(parts?.lead ?? "").lineLimit(1).truncationMode(.tail)
                if let more = parts?.more { Text(more).fixedSize() }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(PanelHoverStyle.row(outset: CGSize(width: PanelHoverStyle.rowOutset.width, height: 2),
                                         held: presented.wrappedValue))
        .help(blockers.joined(separator: ", "))
        .accessibilityLabel("Other apps keeping the Mac awake: " + blockers.joined(separator: ", "))
        .accessibilityHint("Shows the list of apps")
        // Anchored to a 1pt strip: a click on a popover's own anchor would only close it.
        .background(alignment: .bottom) {
            Color.clear.frame(height: 1)
                .detailPopup(isPresented: presented, selection: detailSelection) {
                    AwakeBlockersList(names: blockers).escapeCloses(detailSelection)
                }
        }
        .onDisappear {
            if detailSelection.wrappedValue == .awakeBlockers { detailSelection.wrappedValue = nil }
        }
    }
}

/// Every app keeping the Mac awake, with its icon when it is a running app.
struct AwakeBlockersList: View {
    let names: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Also keeping the Mac awake")
                .font(.body.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(names, id: \.self) { name in
                HStack(spacing: 8) {
                    Group {
                        if let icon = AwakeBlockers.icon(name) {
                            Image(nsImage: icon).resizable()
                        } else {
                            Image(systemName: "gearshape").foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                    Text(name).lineLimit(1).truncationMode(.tail)
                }
            }
        }
        .padding(12)
        .frame(width: 240, alignment: .leading)
    }
}
