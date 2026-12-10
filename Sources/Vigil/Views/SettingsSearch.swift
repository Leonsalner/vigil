import SwiftUI

/// One searchable setting. `anchor` names the row the jump scrolls to and highlights; nil lands on the pane.
struct SettingsSearchEntry: Hashable, Identifiable {
    let title: String
    let pane: SettingsPane
    let section: String
    var keywords = ""
    var anchor: String?

    var id: String { "\(pane.rawValue)/\(section)/\(title)" }
    var breadcrumb: String { section.isEmpty ? pane.rawValue : "\(pane.rawValue) › \(section)" }
}

/// Every row Settings offers, in pane order. Titles match the row labels.
@MainActor enum SettingsSearchIndex {
    static let all: [SettingsSearchEntry] = [
        .init(title: "Show or hide panel", pane: .general, section: "Keyboard Shortcut", keywords: "hotkey shortcut", anchor: "panelShortcut"),
        .init(title: "Check agents every", pane: .general, section: "Checking", keywords: "poll interval T3 frequency seconds", anchor: "pollInterval"),
        .init(title: "Refresh usage every", pane: .general, section: "Checking", keywords: "limits quota minutes", anchor: "usageCadence"),
        .init(title: "Keep usage history", pane: .general, section: "Usage History", keywords: "save readings", anchor: "keepUsageHistory"),
        .init(title: "Delete History…", pane: .general, section: "Usage History", keywords: "saved history clear remove", anchor: "deleteHistory"),
        .init(title: "Command-line tool", pane: .general, section: "Command-line tool", keywords: "cli vigil terminal path", anchor: "commandLineTool"),
        .init(title: "Open Vigil at login", pane: .general, section: "", keywords: "launch startup", anchor: "launchAtLogin"),
        .init(title: "Reopen Vigil after a crash", pane: .general, section: "", keywords: "relaunch restart", anchor: "crashRelaunch"),
        .init(title: "Run Setup…", pane: .general, section: "Setup Assistant", keywords: "onboarding", anchor: "runSetup"),

        .init(title: "Menu bar shows", pane: .menuBar, section: "", keywords: "status item mode agents usage both", anchor: "menuBarMode"),
        .init(title: "Count agents that need you", pane: .menuBar, section: "", keywords: "waiting", anchor: "menuBarWaitingCount"),
        .init(title: "Show usage", pane: .menuBar, section: "Usage Limits", keywords: "limits highest", anchor: "menuBarShowUsage"),
        .init(title: "Hide full limits", pane: .menuBar, section: "Usage Limits", keywords: "100 percent reset", anchor: "menuBarHideFullLimits"),
        .init(title: "Also show others", pane: .menuBar, section: "Usage Limits", keywords: "highest", anchor: "menuBarHighestAlso"),
        .init(title: "Show markers on", pane: .menuBar, section: "Markers", anchor: "markerScope"),
        .init(title: "Show 5-hour marker", pane: .menuBar, section: "Markers", keywords: "5h", anchor: "fiveHourMarker"),
        .init(title: "Show weekly marker", pane: .menuBar, section: "Markers", anchor: "weeklyMarker"),
        .init(title: "Limit names", pane: .menuBar, section: "Accounts in the Menu Bar", keywords: "window names", anchor: "windowNames"),
        .init(title: "Account labels", pane: .menuBar, section: "Accounts in the Menu Bar", keywords: "text", anchor: "accountLabels"),
        .init(title: "Badge position", pane: .menuBar, section: "Accounts in the Menu Bar", anchor: "badgePosition"),
        .init(title: "Account badges", pane: .menuBar, section: "Accounts in the Menu Bar", keywords: "symbol icon", anchor: "badgePosition"),

        .init(title: "Stay awake after agents stop", pane: .keepAwake, section: "After Agents Stop", keywords: "grace delay minutes", anchor: "afterAgentsStop"),
        .init(title: "If tracking is lost, stay awake", pane: .keepAwake, section: "After Agents Stop", keywords: "unknown retry", anchor: "unknownRetry"),
        .init(title: "Keep-Awake Menu", pane: .keepAwake, section: "Keep-Awake Menu", keywords: "hold presets durations timed", anchor: "holdPresets"),
        .init(title: "Put the Mac to sleep when agents finish", pane: .keepAwake, section: "Sleep", anchor: "sleepWhenAgentsFinish"),
        .init(title: "Put the Mac to sleep when a timed hold ends", pane: .keepAwake, section: "Sleep", anchor: "sleepWhenHoldEnds"),
        .init(title: "Sleep when Vigil lets go with the lid closed", pane: .keepAwake, section: "Sleep", anchor: "sleepOnLidClosedRelease"),
        .init(title: "Let agents put the Mac to sleep", pane: .keepAwake, section: "Sleep", keywords: "vigil sleep agent", anchor: "agentSleep"),
        .init(title: "Let the Mac sleep below", pane: .keepAwake, section: "On Battery", keywords: "battery cutoff percent", anchor: "batteryThreshold"),
        .init(title: "Also pause keep-awake I started", pane: .keepAwake, section: "On Battery", keywords: "manual holds battery", anchor: "manualHoldsHonorCutoff"),
        .init(title: "Low battery mode", pane: .keepAwake, section: "On Battery", keywords: "low power energy options check agents polling", anchor: "lowBatteryMode"),
        .init(title: "Keep awake with the lid closed", pane: .keepAwake, section: "Closed Lid", keywords: "clamshell lid pmset admin setup", anchor: "closedLid"),

        .init(title: "Codex accounts", pane: .accounts, section: "Codex", keywords: "second account folder openai", anchor: "codexAccounts"),
        .init(title: "Let the command line use banked resets without asking", pane: .accounts, section: "Codex", keywords: "reset force cli", anchor: "cliResetWithoutAsking"),
        .init(title: "Claude accounts", pane: .accounts, section: "Claude", keywords: "second account config folder anthropic", anchor: "claudeAccounts"),
        .init(title: "Antigravity", pane: .accounts, section: "", keywords: "gemini google account", anchor: "antigravityAccount"),
        .init(title: "Devin", pane: .accounts, section: "", keywords: "account", anchor: "devinAccount"),

        .init(title: "Allow notifications", pane: .notifications, section: "", keywords: "alerts", anchor: "allowNotifications"),
        .init(title: NotificationKind.needsYou.title, pane: .notifications, section: "Agents", keywords: "waiting alert", anchor: "notifyNeedsYou"),
        .init(title: NotificationKind.usageHigh.title, pane: .notifications, section: "Usage", keywords: "usage", anchor: "notifyUsageHigh"),
        .init(title: "High at", pane: .notifications, section: "Usage", keywords: "usage threshold percent", anchor: "notifyUsageThreshold"),
        .init(title: NotificationKind.usageReset.title, pane: .notifications, section: "Usage", keywords: "usage", anchor: "notifyUsageReset"),
        .init(title: NotificationKind.resetExpiry.title, pane: .notifications, section: "Usage", keywords: "expiry", anchor: "notifyResetExpiry"),
        .init(title: NotificationKind.providerIncident.title, pane: .notifications, section: "Usage", keywords: "outage degraded down status", anchor: "notifyProviderIncident"),
        .init(title: "5 minutes before a timed hold ends", pane: .notifications, section: "Keep Awake", keywords: "hold ending", anchor: "notifyHoldEnding"),
        .init(title: "When a timed hold ends but agents keep the Mac awake", pane: .notifications, section: "Keep Awake", keywords: "hold ended", anchor: "notifyHoldEndedAwake"),
    ]

    /// Every query word must appear in the title, place or keywords. Title-prefix matches come first.
    static func matches(_ query: String, in entries: [SettingsSearchEntry] = all) -> [SettingsSearchEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let ranked = entries.enumerated().compactMap { index, entry -> (rank: Int, index: Int, entry: SettingsSearchEntry)? in
            let haystack = [entry.title, entry.pane.rawValue, entry.section, entry.keywords].joined(separator: " ")
            guard words.allSatisfy({ haystack.localizedStandardContains($0) }) else { return nil }
            let rank: Int
            if let range = entry.title.localizedStandardRange(of: trimmed) {
                rank = range.lowerBound == entry.title.startIndex ? 0 : 1
            } else {
                rank = words.allSatisfy { entry.title.localizedStandardContains($0) } ? 2 : 3
            }
            return (rank, index, entry)
        }
        return ranked.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.map(\.entry)
    }
}

/// Settings search state shared by the toolbar field and every pane.
@MainActor @Observable final class SettingsSearch {
    struct Highlight: Equatable {
        let entry: SettingsSearchEntry
        let token: Int
    }

    var query = ""
    private(set) var isExpanded = false
    private(set) var focusRequest = 0
    private(set) var highlight: Highlight?
    private(set) var pendingJump: Highlight?
    @ObservationIgnored var selectPane: (SettingsPane) -> Void = { _ in }
    @ObservationIgnored private var highlightCount = 0
    /// Waits for the pane switch's crossfade before scrolling, then how long the row stays lit.
    @ObservationIgnored var jumpDelay: Duration = .milliseconds(350)
    @ObservationIgnored var highlightDuration: Duration = .seconds(0.8)

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var results: [SettingsSearchEntry] { SettingsSearchIndex.matches(query) }

    func open() {
        isExpanded = true
        focusRequest += 1
    }

    /// Esc clears the text first, then collapses the field.
    func escape() {
        if query.isEmpty { collapse() } else { query = "" }
    }

    func collapse() {
        query = ""
        isExpanded = false
    }

    func pickFirst() {
        if let first = results.first { pick(first) }
    }

    func pick(_ entry: SettingsSearchEntry) {
        collapse()
        highlightCount += 1
        pendingJump = Highlight(entry: entry, token: highlightCount)
        selectPane(entry.pane)
    }

    /// Called by the target pane only after its form is present and the transition has settled.
    func takePendingJump(for pane: SettingsPane, token: Int) -> Highlight? {
        guard let jump = pendingJump, jump.entry.pane == pane, jump.token == token else { return nil }
        pendingJump = nil
        highlight = jump
        Task { [weak self, highlightDuration] in
            try? await Task.sleep(for: highlightDuration)
            if self?.highlight == jump { self?.highlight = nil }
        }
        return jump
    }
}

/// The toolbar control: a magnifier that opens or closes the search row.
struct SettingsSearchButton: View {
    let search: SettingsSearch

    var body: some View {
        Button { search.isExpanded ? search.collapse() : search.open() } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19, weight: .regular))
                // The toolbar tabs include labels below their icons; align to the icon row.
                .offset(y: 4)
                .frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Color.primary)
        .help("Search settings (/)")
        .accessibilityLabel(search.isExpanded ? "Close settings search" : "Search settings")
        .frame(width: 32, height: 32)
    }
}

/// The search row under the toolbar: a borderless field over a hairline.
struct SettingsSearchBar: View {
    @Bindable var search: SettingsSearch
    @FocusState private var focused: Bool
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search settings", text: $search.query)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit { search.pickFirst() }
                .onExitCommand { search.escape() }
                .accessibilityLabel("Search settings")
            if !search.query.isEmpty {
                Button { search.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            Rectangle().fill(.separator).frame(height: 1 / max(displayScale, 1))
        }
        .onAppear { focused = true }
        .onChange(of: search.focusRequest) { focused = true }
    }
}

/// Shown in place of the pane while the field has text.
struct SettingsSearchResults: View {
    let search: SettingsSearch

    var body: some View {
        let results = search.results
        Form {
            if results.isEmpty {
                Text("No settings match “\(search.query.trimmingCharacters(in: .whitespacesAndNewlines))”")
                    .foregroundStyle(.secondary)
            } else {
                Section {
                    ForEach(results) { entry in
                        Button { search.pick(entry) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title)
                                Text(entry.breadcrumb).font(.callout).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(entry.breadcrumb)
                    }
                } footer: {
                    Text("Return opens the first match.").settingsFooter()
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Marks a row as a search target: the jump scrolls to it and lights it briefly.
private struct SettingsAnchor: ViewModifier {
    let anchor: String
    @Environment(SettingsSearch.self) private var search: SettingsSearch?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let lit = search?.highlight?.entry.anchor == anchor
        content
            .background {
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.accentColor.opacity(lit ? 0.18 : 0))
                    .padding(.horizontal, -6)
                    .padding(.vertical, -3)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: lit)
            .id(anchor)
    }
}

extension View {
    func settingsAnchor(_ anchor: String) -> some View { modifier(SettingsAnchor(anchor: anchor)) }
}
