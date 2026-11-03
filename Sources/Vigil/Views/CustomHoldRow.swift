import SwiftUI

/// The panel's inline Custom… row under the Awake line: whole minutes from 1 to 1440.
/// Return starts the hold, Escape closes the row; nothing here is persisted.
struct CustomHoldRow: View {
    /// True while the row shows in an on-screen panel; the field takes focus once it is.
    let panelShown: Bool
    let now: () -> Date
    let start: (KeepAwakeHold) -> Void
    let cancel: () -> Void

    @State private var text: String
    @FocusState private var fieldFocused: Bool

    init(panelShown: Bool, text: String = "", now: @escaping () -> Date = Date.init,
         start: @escaping (KeepAwakeHold) -> Void, cancel: @escaping () -> Void) {
        self.panelShown = panelShown
        self.now = now
        self.start = start
        self.cancel = cancel
        _text = State(initialValue: text)
    }

    var body: some View {
        let minutes = HoldMinutes.parse(text)
        let typed = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hint = minutes.map { HoldMinutes.endText(minutes: $0, now: now()) } ?? "1 to 1440 minutes"
        VStack(alignment: .leading, spacing: 6) {
            Text("Keep awake for")
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField("Minutes", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 72)
                    .focused($fieldFocused)
                    .accessibilityLabel("Keep awake for, minutes")
                    .accessibilityHint(hint)
                Text("min")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Stepper("Minutes",
                        onIncrement: { text = String(HoldMinutes.stepped(text, up: true)) },
                        onDecrement: { text = String(HoldMinutes.stepped(text, up: false)) })
                    .labelsHidden()
                    .accessibilityLabel("Adjust minutes by 15")
                Text(hint)
                    .foregroundStyle(minutes == nil && typed ? Color.red : Color.secondary)
                    .lineLimit(1)
                    .accessibilityHidden(true)
            }
            HStack(spacing: 8) {
                Spacer()
                // Escape closes the row while it is open; the panel stays.
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Start") {
                    if let hold = HoldMinutes.hold(text: text, now: now()) { start(hold) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(minutes == nil)
                .accessibilityLabel("Start keep-awake hold")
            }
            .controlSize(.small)
        }
        .font(.callout)
        .padding(.vertical, 4)
        .onAppear { if panelShown { focusField() } }
        // The panel keeps the row mounted, so each showing starts empty.
        .onChange(of: panelShown) { _, shown in if shown { text = ""; focusField() } }
    }

    /// After this update, so the field is in a key window when focus moves.
    private func focusField() {
        DispatchQueue.main.async { fieldFocused = true }
    }
}
