import AppKit
import Foundation

/// SU1 option (b): Vigil asks macOS to install or remove the one closed-lid sudoers rule
/// through its own administrator prompt. Each is a fixed script, run once after the user's
/// confirmation; the password goes to macOS, never to Vigil. Outside the packaged app (and so
/// under `swift test`) the runner never starts osascript.
extension ClosedLidController {
    public nonisolated static let rulePath = "/etc/sudoers.d/vigil-pmset"

    /// Checks the rule before installing it, leaves an identical file alone, removes only a
    /// file it just installed if checking that file then fails, and always removes its temporary file.
    /// It checks only its own file: a whole-config `visudo -c` also fails on other apps' files with
    /// loose modes (Amphetamine ships a 0644 one), which rolled every install back.
    public nonisolated static func installScript(user: String) -> String? {
        guard let rule = sudoersRule(user: user) else { return nil }
        return """
        set -e
        t=$(/usr/bin/mktemp /tmp/vigil-pmset.XXXXXX)
        trap '/bin/rm -f "$t"' EXIT
        /bin/echo '\(rule)' > "$t"
        /usr/sbin/visudo -cf "$t"
        if /usr/bin/cmp -s "$t" \(rulePath); then exit 0; fi
        /usr/bin/install -m 0440 -o root -g wheel "$t" \(rulePath)
        /usr/sbin/visudo -cf \(rulePath) || { /bin/rm -f \(rulePath); exit 1; }
        """
    }

    public nonisolated static let removeScript = "/bin/rm -f \(rulePath)"

    /// The script travels as an argument, so it needs no AppleScript escaping and no outer shell.
    public nonisolated static func adminArguments(script: String) -> [String] {
        ["-e", "on run argv", "-e", "do shell script (item 1 of argv) with administrator privileges", "-e", "end run", script]
    }

    /// osascript only inside the packaged app; anything else returns 1 without starting it.
    public nonisolated static func defaultAdminRun(_ arguments: [String]) -> Int32 {
        gatedAdminRun(arguments, packaged: NotificationClients.isPackagedApp(bundleID: Bundle.main.bundleIdentifier,
                                                                             path: Bundle.main.bundlePath),
                      run: productionAdminRun)
    }

    nonisolated static func gatedAdminRun(_ arguments: [String], packaged: Bool, run: ([String]) -> Int32) -> Int32 {
        packaged ? run(arguments) : 1
    }

    /// Blocks until macOS's dialog is answered; called off the main thread.
    nonisolated static func productionAdminRun(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return 1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// The rule file checked for Remove Setup…: the real path only in the packaged app.
    nonisolated static var defaultRuleURL: URL? {
        NotificationClients.isPackagedApp(bundleID: Bundle.main.bundleIdentifier, path: Bundle.main.bundlePath)
            ? URL(fileURLWithPath: rulePath) : nil
    }
}

/// Set Up… and Remove Setup… for one closed-lid row. The admin step runs off the main thread;
/// success rechecks at once, any non-zero exit (Cancel included) leaves the state as it was
/// and shows one line.
@MainActor
final class ClosedLidSetup: ObservableObject {
    typealias AdminRun = @Sendable ([String]) -> Int32

    static let failureLine = "The admin step didn’t finish"
    static let removeHint = "Turn off Keep awake with the lid closed first"

    @Published private(set) var isRunning = false
    @Published private(set) var message: String?
    /// Whether the rule file exists (a metadata check; never opened).
    @Published private(set) var ruleExists = false
    let controller: ClosedLidController
    let user: String
    private let ruleURL: URL?
    private let adminRun: AdminRun

    init(controller: ClosedLidController, user: String = NSUserName(), ruleURL: URL? = ClosedLidController.defaultRuleURL,
         adminRun: @escaping AdminRun = { ClosedLidController.defaultAdminRun($0) }) {
        self.controller = controller
        self.user = user
        self.ruleURL = ruleURL
        self.adminRun = adminRun
        refresh()
    }

    var canInstall: Bool { ClosedLidController.installScript(user: user) != nil }
    /// Protection on means sleep may be disabled and retries are running; turn it off first.
    var removeDisabled: Bool { controller.enabled || isRunning }

    func refresh() {
        let exists = ruleURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        if ruleExists != exists { ruleExists = exists }
    }

    @discardableResult
    func install() -> Task<Void, Never>? {
        guard let script = ClosedLidController.installScript(user: user) else { return nil }
        return run(script)
    }

    @discardableResult
    func remove() -> Task<Void, Never>? {
        guard !controller.enabled else { return nil }
        return run(ClosedLidController.removeScript)
    }

    private func run(_ script: String) -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        isRunning = true
        message = nil
        let arguments = ClosedLidController.adminArguments(script: script)
        let adminRun = adminRun
        return Task {
            let status = await Task.detached { adminRun(arguments) }.value
            isRunning = false
            if status == 0 { controller.recheck() } else { message = Self.failureLine }
            refresh()
        }
    }
}

/// The two confirmations; Cancel is the default and Escape cancels.
@MainActor
enum ClosedLidSetupConfirmation {
    static func installAlert(rule: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Set up keep awake with the lid closed?"
        alert.informativeText = "macOS asks for an administrator password, then Vigil saves this rule in \(ClosedLidController.rulePath):\n\n\(rule)\n\nIt lets Vigil turn sleep off and back on with pmset, nothing else."
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        alert.addButton(withTitle: "Set Up").keyEquivalent = ""
        return alert
    }

    static func removeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Remove closed-lid setup?"
        alert.informativeText = "macOS asks for an administrator password, then Vigil deletes \(ClosedLidController.rulePath). Keep awake with the lid closed won’t work until it’s set up again."
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        alert.addButton(withTitle: "Remove").keyEquivalent = ""
        return alert
    }

    static func present(_ alert: NSAlert, onConfirm: @escaping @MainActor () -> Void) {
        guard ModalAlertState.begin(keepsPanelOpen: false) else { return }
        DispatchQueue.main.async {
            let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: AddToPathConfirmation.escapeHandler(window: alert.window) {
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
