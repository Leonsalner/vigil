import Foundation
import Testing
@testable import Vigil

@MainActor
@Suite("Closed-lid app controller (fake pmset runner)")
struct ClosedLidControllerTests {
    @Test("Launch restores sleep, hold disables it, release restores it, and sudo failure shows setup")
    func pmsetLifecycle() {
        var commands: [(String, [String])] = []
        var sleepDisabled = "0"
        var sudoFails = false
        let controller = ClosedLidController(run: { executable, arguments in
            commands.append((executable, arguments))
            if executable == "/usr/bin/sudo" {
                if sudoFails { return (1, Data()) }
                sleepDisabled = arguments.last!
                return (0, Data())
            }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        })
        func writes() -> [String] {
            commands.filter { $0.0 == "/usr/bin/sudo" }.map { $0.1.joined(separator: " ") }
        }
        // Launch with the feature off and SleepDisabled already 0 writes nothing.
        #expect(writes().isEmpty && controller.state == .off)
        controller.enabled = true
        controller.update(wantsHold: true)
        #expect(writes().last == "-n /usr/bin/pmset -a disablesleep 1")
        #expect(controller.state == .active)
        controller.update(wantsHold: false)
        #expect(writes().last == "-n /usr/bin/pmset -a disablesleep 0")
        #expect(controller.state == .inactive)
        controller.update(wantsHold: true)
        controller.enabled = false
        #expect(writes().last == "-n /usr/bin/pmset -a disablesleep 0")
        #expect(controller.state == .off)
        controller.enabled = true
        #expect(controller.state == .active)
        #expect(!controller.releaseForQuit {})
        #expect(writes().last == "-n /usr/bin/pmset -a disablesleep 0")
        sudoFails = true
        controller.update(wantsHold: true)
        #expect(controller.state == .setupNeeded)
        #expect(controller.state.displayLine == "Closed lid: setup needed")
        #expect(controller.state.needsAttention)
        // Feature off with sudo failing: never "setup needed", and hold changes run no sudo.
        controller.update(wantsHold: false)
        controller.enabled = false
        #expect(controller.state == .off && !controller.state.needsAttention)
        let count = writes().count
        controller.update(wantsHold: true)
        controller.update(wantsHold: false)
        controller.tick()
        #expect(writes().count == count && controller.state == .off)
    }

    @Test("A tick re-applies the hold when something else turned sleep back on")
    func tickReappliesHold() {
        var sleepDisabled = "0"
        var writes: [String] = []
        let controller = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" { sleepDisabled = arguments.last!; writes.append(arguments.last!); return (0, Data()) }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        })
        controller.enabled = true
        controller.update(wantsHold: true)
        #expect(controller.state == .active)
        sleepDisabled = "0"
        controller.tick()
        #expect(writes.last == "1")
        #expect(controller.state == .active)
        writes.removeAll()
        controller.tick()
        #expect(writes.isEmpty)
    }

    @Test("The release event fires only on a protected hold-to-release that reads back 0")
    func releaseEvent() {
        var sleepDisabled = "0"
        var stuck = false
        let controller = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" { if !stuck { sleepDisabled = arguments.last! }; return (0, Data()) }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        })
        #expect(controller.releaseCount == 0)
        controller.update(wantsHold: true)
        controller.update(wantsHold: false)
        #expect(controller.releaseCount == 0)
        controller.enabled = true
        controller.update(wantsHold: true)
        controller.update(wantsHold: false)
        #expect(controller.releaseCount == 1)
        controller.update(wantsHold: true)
        controller.enabled = false
        controller.enabled = true
        sleepDisabled = "0"
        controller.tick()
        #expect(controller.releaseCount == 1)
        controller.releaseBlocking()
        #expect(controller.releaseCount == 1)
        controller.enabled = true
        controller.update(wantsHold: true)
        stuck = true
        controller.update(wantsHold: false)
        #expect(controller.state != .inactive && controller.releaseCount == 1)
    }

    @Test("A tick re-apply that keeps failing the same way is logged once, not every tick")
    func stuckReapplyLogsOnce() {
        var sleepDisabled = "0"
        var sudoFails = false
        var notices: [String] = []
        let controller = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" {
                if sudoFails { return (1, Data()) }
                sleepDisabled = arguments.last!
                return (0, Data())
            }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        }, notice: { notices.append($0) })
        controller.enabled = true
        controller.update(wantsHold: true)
        sudoFails = true
        sleepDisabled = "0"
        notices.removeAll()
        for _ in 0..<5 { controller.tick() }
        #expect(notices.count == 2 && notices.first?.hasPrefix("tick: ") == true)
        sudoFails = false
        controller.tick()
        #expect(notices.count == 4 && controller.state == .active)
        controller.tick()
        #expect(notices.count == 4)
        sleepDisabled = "0"
        controller.tick()
        #expect(notices.count == 6)
    }

    @Test("Setup needed survives a tick that reads 0 with no hold, and clears once sudo works")
    func setupNeededSurvivesIdleTick() {
        var sudoFails = true
        var notices: [String] = []
        let controller = ClosedLidController(run: { executable, _ in
            if executable == "/usr/bin/sudo" { return (sudoFails ? 1 : 0, Data()) }
            return (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8))
        }, notice: { notices.append($0) })
        controller.enabled = true
        #expect(controller.state == .setupNeeded)
        notices.removeAll()
        for _ in 0..<3 { controller.tick() }
        #expect(controller.state == .setupNeeded)
        #expect(PanelMenus.untilLidOpensBlocker(controller) == "Closed-lid protection needs setup")
        #expect(notices.count == 2)
        // Sleep still reads off, so agent and after-work sleep requests aren't blocked.
        #expect(controller.sleepReadsOff)
        sudoFails = false
        controller.tick()
        #expect(controller.state == .inactive)
    }

    @Test("A restore that doesn't read back off warns once per episode and clears on a later readback of off")
    func restoreFailedWarning() {
        var sleepDisabled = "0"
        var stuck = false
        var sudoFails = false
        var notices: [String] = []
        let controller = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" {
                if sudoFails { return (1, Data()) }
                if !stuck { sleepDisabled = arguments.last! }
                return (0, Data())
            }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        }, notice: { notices.append($0) })
        func warnings() -> Int { notices.filter { $0.hasPrefix("restore failed") }.count }
        controller.enabled = true
        controller.update(wantsHold: true)
        // Hold ended: the write succeeds but readback still shows 1.
        stuck = true
        controller.update(wantsHold: false)
        #expect(controller.restoreFailed && warnings() == 1)
        // Tick retries stay one episode.
        for _ in 0..<3 { controller.tick() }
        #expect(controller.restoreFailed && warnings() == 1)
        stuck = false
        controller.tick()
        #expect(!controller.restoreFailed)
        // Protection switched off with sudo failing: the 1 stays, so it warns; a manual fix clears it on the next tick.
        controller.update(wantsHold: true)
        sudoFails = true
        controller.enabled = false
        #expect(controller.restoreFailed && warnings() == 2)
        sleepDisabled = "0"
        controller.tick()
        #expect(!controller.restoreFailed)
        // Quit: sudo fails while a hold is on.
        sudoFails = false
        controller.enabled = true
        controller.update(wantsHold: true)
        sudoFails = true
        controller.releaseBlocking()
        #expect(controller.restoreFailed && warnings() == 3)
    }

    @Test("A failed write that still reads back off is not a restore failure")
    func failedWriteReadingOffIsFine() {
        let controller = ClosedLidController(run: { executable, _ in
            if executable == "/usr/bin/sudo" { return (1, Data()) }
            return (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8))
        })
        controller.enabled = true
        controller.update(wantsHold: true)
        controller.update(wantsHold: false)
        controller.releaseBlocking()
        #expect(controller.state == .setupNeeded && !controller.restoreFailed)
    }

    @Test("Setup-needed retries slow from 15 s to 30 s after 2 min and 60 s after 5 min, and reset on a change")
    func retryBackoff() {
        var sudoFails = true
        let controller = ClosedLidController(run: { executable, _ in
            if executable == "/usr/bin/sudo" { return (sudoFails ? 1 : 0, Data()) }
            return (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8))
        })
        controller.enabled = true
        #expect(controller.state == .setupNeeded && controller.tickInterval == 15)
        var intervals: [Int] = []
        for _ in 0..<16 { controller.tick(); intervals.append(controller.tickInterval) }
        #expect(intervals == Array(repeating: 15, count: 7) + Array(repeating: 30, count: 6) + [60, 60, 60])
        controller.enabled = false
        #expect(controller.tickInterval == 15)
        controller.enabled = true
        for _ in 0..<14 { controller.tick() }
        #expect(controller.tickInterval == 60)
        controller.resetRetryBackoff()
        #expect(controller.tickInterval == 15)
        for _ in 0..<14 { controller.tick() }
        // Setup needed clears only after a write that works, and that returns to 15 s.
        sudoFails = false
        controller.tick()
        #expect(controller.state == .inactive && controller.tickInterval == 15)
    }

    @Test("Outside the packaged app the default runner never runs sudo or pmset")
    func defaultRunIsInertUnderTests() throws {
        let result = try ClosedLidController.defaultRun("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"])
        #expect(result.status == 1 && result.output.isEmpty)
    }

    @Test("The sudoers rule names the given account; any other name gets no rule")
    func ruleForUser() {
        #expect(ClosedLidController.sudoersRule(user: "sam")
            == "sam ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0")
        #expect(ClosedLidController.sudoersRule(user: "_svc.a-1") != nil)
        for bad in ["", "Sam", "sam smith", "sam'x", "sam$x", "sam\nroot", "sam\\x", "1sam", "sam\"", "sam;rm"] {
            #expect(ClosedLidController.sudoersRule(user: bad) == nil, "accepted \(bad)")
            #expect(ClosedLidController.setupCommand(user: bad) == nil)
        }
    }

    @Test("The copied command checks the rule before installing it")
    func setupCommandOrder() throws {
        let command = try #require(ClosedLidController.setupCommand(user: "sam"))
        #expect(command == "t=$(mktemp) && echo 'sam ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0' > \"$t\" && sudo visudo -cf \"$t\" && sudo install -m 0440 -o root -g wheel \"$t\" /etc/sudoers.d/vigil-pmset; rm -f \"$t\"")
        let check = try #require(command.range(of: "visudo -cf"))
        let install = try #require(command.range(of: "install -m 0440"))
        #expect(check.lowerBound < install.lowerBound)
        #expect(!command.contains("tee"))
    }

    @Test("Check Again clears setup needed without waiting for a tick and returns to 15 s retries")
    func recheckClearsSetup() {
        var sudoWorks = false
        var sleepDisabled = "0"
        let controller = ClosedLidController(run: { executable, arguments in
            if executable == "/usr/bin/sudo" {
                guard sudoWorks else { return (1, Data()) }
                sleepDisabled = arguments.last!
                return (0, Data())
            }
            return (0, Data("System-wide power settings:\n SleepDisabled \(sleepDisabled)\n".utf8))
        })
        controller.recheck()
        #expect(controller.state == .off)
        controller.enabled = true
        #expect(controller.state == .setupNeeded)
        for _ in 0..<10 { controller.tick() }
        #expect(controller.tickInterval == 30)
        sudoWorks = true
        controller.recheck()
        #expect(controller.state == .inactive && controller.tickInterval == 15)
    }
}
