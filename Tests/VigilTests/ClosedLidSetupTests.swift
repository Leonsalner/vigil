import AppKit
import Foundation
import Testing
@testable import Vigil

/// Records admin runs instead of starting osascript.
private final class AdminRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var runs: [[String]] = []
    var status: Int32 = 0
    var onRun: (@Sendable () -> Void)?
    func run(_ arguments: [String]) -> Int32 {
        lock.withLock { runs.append(arguments) }
        onRun?()
        return lock.withLock { status }
    }
    var all: [[String]] { lock.withLock { runs } }
}

@MainActor
@Suite("Closed-lid one-click setup and removal (SU1)")
struct ClosedLidSetupTests {
    private static let rule = "sam ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0"

    @Test("Install script: exact text, validates before installing, identical file untouched, rollback")
    func installScript() throws {
        let script = try #require(ClosedLidController.installScript(user: "sam"))
        #expect(script == """
        set -e
        t=$(/usr/bin/mktemp /tmp/vigil-pmset.XXXXXX)
        trap '/bin/rm -f "$t"' EXIT
        /bin/echo '\(Self.rule)' > "$t"
        /usr/sbin/visudo -cf "$t"
        if /usr/bin/cmp -s "$t" /etc/sudoers.d/vigil-pmset; then exit 0; fi
        /usr/bin/install -m 0440 -o root -g wheel "$t" /etc/sudoers.d/vigil-pmset
        /usr/sbin/visudo -cf /etc/sudoers.d/vigil-pmset || { /bin/rm -f /etc/sudoers.d/vigil-pmset; exit 1; }
        """)
        let lines = script.split(separator: "\n").map(String.init)
        let check = try #require(lines.firstIndex { $0.hasPrefix("/usr/sbin/visudo -cf") })
        let same = try #require(lines.firstIndex { $0.contains("cmp -s") && $0.hasSuffix("then exit 0; fi") })
        let install = try #require(lines.firstIndex { $0.hasPrefix("/usr/bin/install") })
        #expect(check < same && same < install)
        #expect(lines.last == "/usr/sbin/visudo -cf /etc/sudoers.d/vigil-pmset || { /bin/rm -f /etc/sudoers.d/vigil-pmset; exit 1; }")
        // Regression: a whole-config check fails on other apps' loose-mode files and rolled the install back.
        #expect(!lines.contains { $0.hasPrefix("/usr/sbin/visudo -c ") })
        for bad in ["", "Sam", "sam x", "sam'", "sam$(id)", "sam\nroot"] {
            #expect(ClosedLidController.installScript(user: bad) == nil)
        }
        #expect(ClosedLidController.removeScript == "/bin/rm -f /etc/sudoers.d/vigil-pmset")
        #expect(ClosedLidController.adminArguments(script: "S") == [
            "-e", "on run argv", "-e", "do shell script (item 1 of argv) with administrator privileges", "-e", "end run", "S",
        ])
    }

    @Test("The admin runner never starts osascript outside the packaged app")
    func runnerInert() {
        #expect(!NotificationClients.isPackagedApp(bundleID: Bundle.main.bundleIdentifier, path: Bundle.main.bundlePath))
        var ran = false
        #expect(ClosedLidController.gatedAdminRun(["-e", "x"], packaged: false) { _ in ran = true; return 0 } == 1)
        #expect(!ran)
        #expect(ClosedLidController.gatedAdminRun(["-e", "x"], packaged: true) { _ in ran = true; return 0 } == 0 && ran)
        #expect(ClosedLidController.defaultRuleURL == nil)
        // Default ClosedLidSetup under tests: no rule file is looked at, so Remove stays hidden.
        let setup = ClosedLidSetup(controller: ClosedLidController(run: { _, _ in (1, Data()) }), user: "sam")
        #expect(!setup.ruleExists)
    }

    private func controller(sudoWorks: @escaping () -> Bool) -> ClosedLidController {
        var sleepDisabled = "0"
        return ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" {
                guard sudoWorks() else { return (1, Data()) }
                sleepDisabled = arguments.last!
                return (0, Data())
            }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        })
    }

    @Test("Set Up: success rechecks at once; a non-zero exit keeps the state and shows one line")
    func install() async throws {
        var installed = false
        let lid = controller(sudoWorks: { installed })
        lid.enabled = true
        #expect(lid.state == .setupNeeded)
        let recorder = AdminRecorder()
        recorder.status = 1
        let setup = ClosedLidSetup(controller: lid, user: "sam", ruleURL: nil, adminRun: { recorder.run($0) })
        await setup.install()?.value
        #expect(lid.state == .setupNeeded && setup.message == ClosedLidSetup.failureLine && !setup.isRunning)
        #expect(recorder.all.count == 1)
        #expect(recorder.all.first == ClosedLidController.adminArguments(script: ClosedLidController.installScript(user: "sam")!))

        recorder.status = 0
        installed = true
        await setup.install()?.value
        #expect(lid.state == .inactive && setup.message == nil && lid.tickInterval == 15)

        let badName = ClosedLidSetup(controller: lid, user: "Bad Name", ruleURL: nil, adminRun: { recorder.run($0) })
        #expect(!badName.canInstall && badName.install() == nil && recorder.all.count == 2)
    }

    @Test("Remove: hidden without the rule file, disabled while protection is on, then removes and rechecks")
    func remove() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-rule-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rule = dir.appendingPathComponent("vigil-pmset")
        let lid = controller(sudoWorks: { true })
        let recorder = AdminRecorder()

        let missing = ClosedLidSetup(controller: lid, user: "sam", ruleURL: rule, adminRun: { recorder.run($0) })
        #expect(!missing.ruleExists)

        try Data(Self.rule.utf8).write(to: rule)
        // Stands in for the admin step: removes the injected file, never /etc.
        recorder.onRun = { try? FileManager.default.removeItem(at: rule) }
        let setup = ClosedLidSetup(controller: lid, user: "sam", ruleURL: rule, adminRun: { recorder.run($0) })
        #expect(setup.ruleExists)
        lid.enabled = true
        #expect(setup.removeDisabled && setup.remove() == nil && recorder.all.isEmpty)
        lid.enabled = false
        #expect(!setup.removeDisabled)
        await setup.remove()?.value
        #expect(recorder.all == [ClosedLidController.adminArguments(script: ClosedLidController.removeScript)])
        #expect(!setup.ruleExists && setup.message == nil)
    }

    @Test("Both confirmations default to Cancel and name the file")
    func confirmations() {
        let install = ClosedLidSetupConfirmation.installAlert(rule: Self.rule)
        #expect(install.buttons.map(\.title) == ["Cancel", "Set Up"])
        #expect(install.buttons.first?.keyEquivalent == "\r")
        #expect(install.informativeText.contains("/etc/sudoers.d/vigil-pmset") && install.informativeText.contains(Self.rule))
        let remove = ClosedLidSetupConfirmation.removeAlert()
        #expect(remove.buttons.map(\.title) == ["Cancel", "Remove"])
        #expect(remove.buttons.first?.keyEquivalent == "\r")
        #expect(remove.informativeText.contains("/etc/sudoers.d/vigil-pmset"))
    }
}
