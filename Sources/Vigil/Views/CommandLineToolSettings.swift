import AppKit
import SwiftUI
import VigilCLICore

/// Settings › General › Command-line tool: where `vigil` is, Copy, and "Add to PATH…".
struct CommandLineToolSettings: View {
    /// The bundled helper; nil when running unpackaged.
    static var helperURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/vigil")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    let helper: URL? = Self.helperURL
    @State private var message: String?

    var body: some View {
        LabeledContent("Path") {
            HStack(spacing: 6) {
                Text(helper?.path ?? "Only in the packaged app")
                    .font(.callout.monospaced())
                    .foregroundStyle(helper == nil ? .secondary : .primary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Copy") {
                    guard let helper else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(helper.path, forType: .string)
                    message = "Path copied"
                }
                .disabled(helper == nil)
            }
        }
        LabeledContent("Terminal") {
            Button("Add to PATH…") {
                guard let helper else { return }
                AddToPathConfirmation.present(target: helper) { message = Self.text(CLIPathLink.link(target: helper, at: CLIPathLink.defaultLinkURL())) }
            }
            .disabled(helper == nil)
        }
        if let message {
            Text(message).font(.callout).foregroundStyle(.secondary)
        }
    }

    static func text(_ outcome: CLIPathLink.Outcome) -> String {
        switch outcome {
        case .created: "Linked ~/.local/bin/vigil"
        case .alreadyLinked: "~/.local/bin/vigil already points here"
        case .replacedLink: "Updated the link at ~/.local/bin/vigil"
        case .refused(let reason): reason
        }
    }
}

/// Asks before creating the link; Cancel is the default.
@MainActor
enum AddToPathConfirmation {
    static let message = "Add vigil to PATH?"

    static func makeAlert(target: URL) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = "Creates a link at ~/.local/bin/vigil to \(target.path). An existing link there is replaced; any other file is left alone. ~/.local/bin must be on your PATH."
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        alert.addButton(withTitle: "Add").keyEquivalent = ""
        return alert
    }

    /// Return is taken by Cancel, so NSAlert no longer maps Escape to it: Escape in the alert's
    /// window stops the modal as Cancel, as in `ResetConfirmation`. Other keys pass through.
    static func escapeHandler(window: NSWindow, stop: @escaping () -> Void) -> (NSEvent) -> NSEvent? {
        { [weak window] event in
            guard ResetConfirmation.isEscape(event), let window, event.windowNumber == window.windowNumber else { return event }
            stop()
            return nil
        }
    }

    static func present(target: URL, onConfirm: @escaping @MainActor () -> Void) {
        guard ModalAlertState.begin(keepsPanelOpen: false) else { return }
        DispatchQueue.main.async {
            let alert = makeAlert(target: target)
            let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: escapeHandler(window: alert.window) {
                NSApp.stopModal(withCode: .alertFirstButtonReturn)
            })
            let response = alert.runModal()
            monitor.map(NSEvent.removeMonitor)
            alert.window.orderOut(nil)
            ModalAlertState.finish()
            if response == .alertSecondButtonReturn { onConfirm() }
        }
    }
}
