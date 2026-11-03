import AppKit
import SwiftUI

/// One line under a provider's accounts while its status page reports an incident (PI1):
/// "⚠︎ Codex degraded · since 07:41  [Status page]".
struct ProviderIncidentLine: View {
    let provider: StatusProvider
    let snapshot: ProviderStatusSnapshot
    let now: Date

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(ProviderStatusText.line(provider, snapshot, now: now))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            PanelActionButton(title: "Status page") { NSWorkspace.shared.open(provider.pageURL) }
                .help(Self.buttonHelp(provider, snapshot))
        }
        .font(.callout)
        .help(Self.rowHelp(provider, snapshot, now: now))
        .accessibilityElement(children: .combine)
    }

    /// The row's tooltip: the full incident title, else the full line, since the line truncates.
    nonisolated static func rowHelp(_ provider: StatusProvider, _ snapshot: ProviderStatusSnapshot, now: Date) -> String {
        snapshot.reading.incidentName ?? ProviderStatusText.line(provider, snapshot, now: now)
    }

    /// PI1: the incident name is the button's tooltip, e.g. "Elevated errors · Open status.openai.com".
    nonisolated static func buttonHelp(_ provider: StatusProvider, _ snapshot: ProviderStatusSnapshot) -> String {
        let open = "Open \(provider.pageURL.host() ?? "the status page")"
        return snapshot.reading.incidentName.map { "\($0) · \(open)" } ?? open
    }
}

extension ProviderStatusStore {
    /// Never checks anything; the default for views and tests without the app's store.
    static let inert = ProviderStatusStore()
}
