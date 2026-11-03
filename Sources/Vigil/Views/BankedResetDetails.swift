import SwiftUI

struct BankedResetDetails: View {
    let name: String
    let summary: BankedResets?
    let stale: Bool
    let age: TimeInterval?
    let now: Date
    var atRiskLimits: [String] = []
    var reset: CodexResetAvailability = .hidden
    var status: CodexResetStatus?
    var maxHeight: CGFloat = 310
    var onUse: () -> Void = {}
    @State private var fixedHeight: CGFloat = 0
    @State private var listHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0

    private static let inset: CGFloat = 12

    /// The header's right side: "2 banked resets".
    static func countText(_ summary: BankedResets?) -> String {
        guard let summary else { return "Banked resets" }
        return summary.count == 1 ? "1 banked reset" : "\(summary.count) banked resets"
    }

    /// One row: short expiry at left; at right "in 2d", orange under a day, or "due" once past.
    static func row(_ reset: BankedReset, now: Date) -> (date: String, relative: String?, urgent: Bool, help: String) {
        guard let expiry = reset.expiry else { return ("Expiry not reported", nil, false, "Expiry not reported") }
        let remaining = expiry.timeIntervalSince(now)
        let date = expiry.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
        let help = "Expires \(UsageFormat.detail(expiry))" + (remaining <= 0 ? " · awaiting refresh" : "")
        return (date, remaining <= 0 ? "due" : "in \(UsageFormat.age(max(60, remaining)))", remaining <= 86_400, help)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    PopupHeader(name: name, provider: .codex, trailing: Self.countText(summary))
                    if !stale, !atRiskLimits.isEmpty, (summary?.count ?? 0) > 0 {
                        Text("Reset available · \(atRiskLimits.joined(separator: ", "))").foregroundStyle(.orange)
                    }
                    if stale {
                        Text("Last known" + (age.map { " · updated \(UsageFormat.age($0)) ago" } ?? "")).foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .background(heightReader { fixedHeight = $0 })
                Divider()
                ScrollView {
                    list.background(heightReader { listHeight = $0 })
                }
                .frame(height: min(listHeight, max(40, maxHeight - fixedHeight - footerHeight - 10 - 2 * Self.inset)))
            }
            .padding(Self.inset)
            if status != nil || reset != .hidden {
                VStack(spacing: 0) {
                    Divider()
                    footer.padding(.horizontal, Self.inset).padding(.vertical, 10)
                }
                .background(heightReader { footerHeight = $0 })
            }
        }
        .frame(width: QuotaAccountDetails.width)
    }

    /// Outside the scrolling list, so the action stays visible however long the list is.
    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let status { ResetStatusLine(status: status) }
            if reset != .hidden {
                HStack {
                    // Why the button is off, shown rather than only on hover.
                    if let disabledReason {
                        Text(disabledReason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("Use Reset…", action: onUse)
                        .controlSize(.small)
                        .disabled(disabledReason != nil)
                        .help(disabledReason ?? "Use one banked reset after confirmation")
                        .accessibilityHint(disabledReason ?? "Asks for confirmation before using one reset")
                }
            }
        }
    }

    private var disabledReason: String? {
        if case .disabled(let reason) = reset { return reason }
        return nil
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let summary {
                ForEach(Array(summary.available.enumerated()), id: \.offset) { index, reset in
                    // The first row is the soonest: the one Use Reset uses.
                    resetRow(Self.row(reset, now: now), next: index == 0)
                }
                if summary.missingDetailCount > 0 {
                    Text("\(summary.missingDetailCount) more · expiry not reported").foregroundStyle(.secondary)
                }
                if summary.count == 0 { Text("No banked resets available") }
            } else {
                Text("Available resets not reported")
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func resetRow(_ row: (date: String, relative: String?, urgent: Bool, help: String), next: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(row.date).lineLimit(1)
            if next { Text("next").font(.caption.weight(.medium)).foregroundStyle(.secondary) }
            Spacer(minLength: 6)
            if let relative = row.relative {
                Text(relative).monospacedDigit().foregroundStyle(row.urgent ? Color.orange : Color.secondary)
            }
        }
        .help(row.help)
        .accessibilityElement(children: .combine)
    }

    private func heightReader(_ update: @escaping (CGFloat) -> Void) -> some View {
        GeometryReader { geometry in
            Color.clear
                .onAppear { update(geometry.size.height) }
                .onChange(of: geometry.size.height) { _, height in update(height) }
        }
    }
}

/// Reset use progress or its fixed outcome text, in the account block and the details footer.
struct ResetStatusLine: View {
    let status: CodexResetStatus

    var body: some View {
        switch status {
        case .running:
            UsageStatusLine(text: "Using reset…", symbol: "hourglass", isError: false) { EmptyView() }
        case .finished(let report):
            UsageStatusLine(text: report.statusText,
                            symbol: report.isSuccess ? "checkmark.circle" : (report.isError ? "exclamationmark.triangle.fill" : "info.circle"),
                            isError: report.isError) { EmptyView() }
        }
    }
}
