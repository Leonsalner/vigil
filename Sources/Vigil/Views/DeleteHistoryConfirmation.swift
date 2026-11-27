import AppKit

/// "Delete usage history?": Cancel is the default (Return) and Escape cancels, as in
/// `ResetConfirmation`. Only the deliberately chosen "Delete" button deletes.
@MainActor
enum DeleteHistoryConfirmation {
    static let message = "Delete usage history?"
    static let informative = "Removes the saved readings and summaries from this Mac. This can’t be undone."

    static func makeAlert(message: String = message, informative: String = informative) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = informative
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        let delete = alert.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        return alert
    }

    static func present(message: String = message, informative: String = informative, onConfirm: @escaping @MainActor () -> Void) {
        guard ModalAlertState.begin(keepsPanelOpen: false) else { return }
        DispatchQueue.main.async {
            let alert = makeAlert(message: message, informative: informative)
            let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard ResetConfirmation.isEscape(event), event.window === alert.window else { return event }
                NSApp.stopModal(withCode: .alertFirstButtonReturn)
                return nil
            }
            let response = alert.runModal()
            monitor.map(NSEvent.removeMonitor)
            alert.window.orderOut(nil)
            ModalAlertState.finish()
            if response == .alertSecondButtonReturn { onConfirm() }
        }
    }
}
