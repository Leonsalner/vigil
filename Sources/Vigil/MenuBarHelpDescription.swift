import Foundation

/// The "Reading your menu bar" ⓘ (UI5, amended 2026-10-27): one plain sentence for each visible
/// part of the live readout. Pure: everything comes from the resolved presentation and preferences.
public enum MenuBarHelpDescription {
    public struct Line: Equatable, Sendable {
        public enum Term: Equatable, Sendable {
            /// Drawn as that one slot, exactly as the bar draws it.
            case slot(MenuBarSlot)
            /// Drawn as the status icon (and waiting count).
            case status
            /// A short bold word.
            case text(String)
        }

        public var term: Term
        public var text: String
    }

    /// Shown under the lines, for whatever they cannot describe.
    public static let footer = "Hover over Vigil in the menu bar for a short summary; open the panel for reset times and full details."

    public static func lines(_ presentation: MenuBarPresentation) -> [Line] {
        var lines: [Line] = []
        if presentation.showsStatus {
            lines.append(Line(term: .status, text: statusText(presentation)))
        }
        for slot in presentation.slots {
            lines.append(Line(term: .slot(slot), text: slotText(slot, marker: presentation.limitMarker(for: slot))))
        }
        if let reason = presentation.hiddenReason {
            lines.append(Line(term: .text("No limits"), text: hiddenText(reason)))
        }
        if presentation.labels == .marksAndTags {
            var tags: [String] = []
            for tag in presentation.slots.compactMap(\.tag) where !tags.contains(tag) { tags.append(tag) }
            let hasSymbol = presentation.slots.contains { $0.tagSymbol != nil }
            if !tags.isEmpty || hasSymbol {
                let named = tags.isEmpty ? "symbol" : tags.joined(separator: " and ")
                lines.append(Line(
                    term: .text(tags.isEmpty ? "Badge" : tags.joined(separator: " ")),
                    text: "The small \(named) by a logo \(tags.count > 1 ? "are account badges" : "is an account badge"). "
                        + "They tell your accounts apart. Change them in Settings › Accounts."
                ))
            }
        }
        return lines
    }

    static func accountName(_ account: AccountRef) -> String {
        switch account {
        case .codex: "Codex 1"
        case .codex2: "Codex 2"
        case .claude: "Claude"
        case .claude2: "Claude 2"
        case .antigravity: "Antigravity"
        case .devin: "Devin"
        }
    }

    private static func limitName(_ kind: MenuBarWindowKind, _ slot: MenuBarSlot) -> String {
        switch kind {
        case .fiveHour: "5-hour limit"
        case .weekly: "weekly limit"
        case .model(let id): "\(slot.limitLabel ?? id.capitalized) weekly limit"
        case .bucket(let id): "\(slot.limitLabel ?? id) limit"
        }
    }

    private static func statusText(_ presentation: MenuBarPresentation) -> String {
        guard presentation.statusIsLive else { return "The Vigil icon is shown because no usage limits are visible." }
        var text = switch presentation.aggregate {
        case .working: "Agent status: an agent is working."
        case .waiting: "Agent status: an agent needs you."
        case .unknown: "Agent status: Vigil can’t tell what your agents are doing."
        case .idle: "Agent status: no agent is working."
        }
        if let count = presentation.count { text += " The \(count) is how many agents need you." }
        return text
    }

    private static func slotText(_ slot: MenuBarSlot, marker: MenuBarLimitMarker?) -> String {
        guard case .window(let account, let kind) = slot.identity else {
            return "\(slot.provider.displayName): usage can’t be read right now."
        }
        let name = accountName(account), limit = limitName(kind, slot)
        let explicit = slot.selections.contains { $0.kind != .highest }
        // A Highest used placeholder stands for the whole account, not one limit.
        if slot.percent == nil, !explicit {
            return slot.valueText == "…" ? "\(name): reading usage." : "\(name): usage can’t be read right now."
        }
        var text: String
        switch slot.valueText {
        case "…": text = "\(name): still reading its \(limit)."
        case "!": text = "\(name): its \(limit) can’t be read right now."
        default: text = "\(name): \(slot.valueText) of its \(limit) used."
        }
        if let marker {
            text += " The small \(marker.label) means \(marker == .fiveHour ? "5-hour" : "weekly")."
        }
        if slot.percent != nil, slot.degraded {
            text += slot.highestRole == nil
                ? " Dimmed because this is the last known value, not a current one."
                : " Dimmed because this value may be out of date, or some limits could not be checked."
        }
        if slot.percent != nil {
            switch slot.highestRole {
            case .winner?: text += " Shown by Highest used: it is the account’s highest percentage used."
            case .other?: text += " Also shown because it is at or above your Also show others percentage."
            case nil: break
            }
        }
        return text
    }

    private static func hiddenText(_ reason: MenuBarHiddenReason) -> String {
        switch reason {
        case .statusMode: "Menu bar shows is set to Agent status, so usage limits appear only in the panel."
        case .noneSelected: "No limits are selected under Usage Limits."
        case .belowThreshold: "The selected limits are below the percentage set in Show usage."
        case .onlyWhenStaleOrFailing: "Your display rule shows limits only when readings are out of date or unavailable."
        case .notReported: "The selected limits are not currently reported, or their accounts aren’t set up."
        }
    }
}
