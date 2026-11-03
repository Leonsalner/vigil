import AppKit

/// "Use one reset?": a native alert where Cancel is the default (Return) and Escape cancels.
/// Only the deliberately chosen second button, "Use Reset", is affirmative.
@MainActor
enum ResetConfirmation {
    static func text(name: String, request: CodexResetRequest, priorUnknown: Bool) -> (message: String, informative: String) {
        let slot = request.account.rawValue
        let account = name == slot ? slot : "\(name) (\(slot))"
        let target = if request.providerChooses {
            "The provider will choose an available reset; its expiry is not known."
        } else if let expiry = request.expiry {
            "Uses the soonest reported reset, which expires \(UsageFormat.detail(expiry))."
        } else {
            "Uses the soonest reported reset; its expiry is not known."
        }
        let warning = priorUnknown ? "\n\nA previous reset attempt on this account had an unknown result. Refresh to check before using another." : ""
        return ("Use one reset?", "Account: \(account)\n\(target)\nThis can’t be undone.\(warning)")
    }

    static func makeAlert(message: String, informative: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = informative
        // NSAlert gives a "Cancel" button Escape, leaving no Return default; Return is set here
        // and Escape is mapped to Cancel while the alert runs.
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        let use = alert.addButton(withTitle: "Use Reset")
        use.hasDestructiveAction = true
        use.keyEquivalent = ""
        return alert
    }

    static func isAffirmative(_ response: NSApplication.ModalResponse) -> Bool { response == .alertSecondButtonReturn }

    /// Escape (key code 53) in the alert window ends the modal as Cancel.
    static func isEscape(_ event: NSEvent) -> Bool { event.type == .keyDown && event.keyCode == 53 }

    static func present(name: String, request: CodexResetRequest, priorUnknown: Bool, onConfirm: @escaping @MainActor () -> Void) {
        guard ModalAlertState.begin(keepsPanelOpen: true) else { return }
        DispatchQueue.main.async {
            let text = text(name: name, request: request, priorUnknown: priorUnknown)
            let alert = makeAlert(message: text.message, informative: text.informative)
            let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard isEscape(event), event.window === alert.window else { return event }
                NSApp.stopModal(withCode: .alertFirstButtonReturn)
                return nil
            }
            NSApp.activate()
            let response = alert.runModal()
            monitor.map(NSEvent.removeMonitor)
            alert.window.orderOut(nil)
            ModalAlertState.finish()
            if isAffirmative(response) { onConfirm() }
        }
    }
}
