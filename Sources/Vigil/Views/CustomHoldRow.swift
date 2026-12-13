import SwiftUI

/// "For N min" or "Until HH:MM": the entry shared by the panel's Custom… row and Settings.
struct HoldEntry: View {
    @Binding var until: Bool
    @Binding var text: String
    @Binding var time: Date
    var fieldFocused: FocusState<Bool>.Binding

    /// The typed choice; nil while the minutes are not a whole number from 1 to 1440.
    static func choice(until: Bool, text: String, time: Date, calendar: Calendar = .current) -> RightNowHold? {
        guard until else { return HoldMinutes.parse(text).map { .timed(TimeInterval($0) * 60) } }
        let parts = calendar.dateComponents([.hour, .minute], from: time)
        return .untilClock(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
    }

    /// The next full hour, where the time field starts.
    static func startTime(now: Date, calendar: Calendar = .current) -> Date {
        calendar.nextDate(after: now, matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime) ?? now
    }

    var body: some View {
        Picker("Keep awake for a duration or until a time", selection: $until) {
            Text("For").tag(false)
            Text("Until").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        if until {
            DatePicker("Keep awake until", selection: $time, displayedComponents: .hourAndMinute)
                .labelsHidden()
                .fixedSize()
        } else {
            TextField("Minutes", text: $text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 72)
                .focused(fieldFocused)
                .accessibilityLabel("Keep awake for, minutes")
            Text("min")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Stepper("Minutes",
                    onIncrement: { text = String(HoldMinutes.stepped(text, up: true)) },
                    onDecrement: { text = String(HoldMinutes.stepped(text, up: false)) })
                .labelsHidden()
                .accessibilityLabel("Adjust minutes by 15")
        }
    }
}

/// The panel's inline Custom… row under the Awake line: whole minutes from 1 to 1440, or a clock time.
/// Return starts the hold, Escape closes the row; nothing here is persisted.
struct CustomHoldRow: View {
    /// True while the row shows in an on-screen panel; the field takes focus once it is.
    let panelShown: Bool
    @Environment(RelativeTimeClock.self) private var clock: RelativeTimeClock?
    let now: () -> Date
    let start: (KeepAwakeHold) -> Void
    let cancel: () -> Void

    @State private var until: Bool
    @State private var text: String
    @State private var time: Date
    @FocusState private var fieldFocused: Bool

    init(panelShown: Bool, until: Bool = false, text: String = "", now: @escaping () -> Date = Date.init,
         start: @escaping (KeepAwakeHold) -> Void, cancel: @escaping () -> Void) {
        self.panelShown = panelShown
        self.now = now
        self.start = start
        self.cancel = cancel
        _until = State(initialValue: until)
        _text = State(initialValue: text)
        _time = State(initialValue: HoldEntry.startTime(now: now()))
    }

    var body: some View {
        let date = panelShown ? clock?.now ?? now() : now()
        let hold = HoldEntry.choice(until: until, text: text, time: time)?.hold(now: date)
        let typed = until || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hint: String = if case .until(let end) = hold { HoldMinutes.untilText(end, now: date) } else { "1 to 1440 minutes" }
        VStack(alignment: .leading, spacing: 6) {
            Text("Keep awake")
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                HoldEntry(until: $until, text: $text, time: $time, fieldFocused: $fieldFocused)
            }
            // The hint shares the buttons' line: beside the entry it is clipped at the panel's width.
            HStack(spacing: 8) {
                Text(hint)
                    .foregroundStyle(hold == nil && typed ? Color.red : Color.secondary)
                    .lineLimit(1)
                Spacer()
                // Escape closes the row while it is open; the panel stays.
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                // Resolved at the click, not when the row was drawn.
                Button("Start") {
                    if let hold = HoldEntry.choice(until: until, text: text, time: time)?.hold(now: now()) { start(hold) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(hold == nil)
                .accessibilityLabel("Start keep-awake hold")
            }
            .controlSize(.small)
        }
        .font(.callout)
        .padding(.vertical, 4)
        .onAppear { if panelShown { focusField() } }
        // The panel keeps the row mounted, so each showing starts empty.
        .onChange(of: panelShown) { _, shown in
            if shown { until = false; text = ""; time = HoldEntry.startTime(now: now()); focusField() }
        }
    }

    /// After this update, so the field is in a key window when focus moves.
    private func focusField() {
        DispatchQueue.main.async { fieldFocused = true }
    }
}
