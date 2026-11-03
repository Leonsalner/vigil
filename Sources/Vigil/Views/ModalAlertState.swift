import AppKit

/// Alerts share the transient panel's close guard and prevent stacked modals.
@MainActor
enum ModalAlertState {
    private(set) static var isRunning = false
    private(set) static var keepsPanelOpen = false

    static func begin(keepsPanelOpen: Bool) -> Bool {
        guard !isRunning else { return false }
        isRunning = true
        Self.keepsPanelOpen = keepsPanelOpen
        return true
    }

    static func finish() {
        // Let the dismissing click or key finish before releasing the panel's close guard.
        DispatchQueue.main.async {
            isRunning = false
            keepsPanelOpen = false
        }
    }
}
