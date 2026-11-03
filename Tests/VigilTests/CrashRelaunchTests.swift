import Foundation
import Testing
@testable import Vigil

@MainActor
private final class WatcherFake: @MainActor SettingsStorage {
    var values: [String: Any] = [:]
    var time: TimeInterval = 100
    var callbacks: [@MainActor () -> Void] = []
    var delays: [TimeInterval] = []
    var calls: [String] = []
    var fails = false
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func controller(packaged: Bool = true) -> CrashRelaunch {
        CrashRelaunch(storage: self, packaged: packaged, io: WatcherIO(
            makePipe: { self.calls.append("pipe"); return (10, 11) },
            spawn: { fd in
                self.calls.append("spawn \(fd)")
                if self.fails { throw POSIXError(.EIO) }
            },
            writeStop: { self.calls.append("stop\n fd=\($0)") },
            close: { self.calls.append("close \($0)") }
        ), now: { self.time }, schedule: { delay, action in
            self.delays.append(delay)
            self.callbacks.append(action)
        })
    }
    func advance(_ seconds: TimeInterval) {
        time += seconds
        let pending = callbacks
        callbacks = []
        pending.forEach { $0() }
    }
}

@MainActor
struct CrashRelaunchTests {
    @Test func defaultOnButWaitsThirtySecondsAndNeverStartsTwice() {
        let fake = WatcherFake()
        let recovery = fake.controller()
        #expect(recovery.isOn)
        recovery.start()
        recovery.start()
        #expect(fake.calls.isEmpty)
        #expect(fake.delays == [30])
        fake.advance(30)
        recovery.start()
        recovery.set(true)
        #expect(fake.calls == ["pipe", "spawn 10", "close 10"])
    }

    @Test func unpackagedNeverSpawns() {
        let fake = WatcherFake()
        let recovery = fake.controller(packaged: false)
        recovery.start()
        fake.advance(31)
        recovery.set(true)
        #expect(fake.calls.isEmpty)
        #expect(fake.callbacks.isEmpty)
    }

    @Test func savedOffAndLaterOnRespectOriginalLaunchDelay() {
        let fake = WatcherFake()
        fake.values[CrashRelaunch.settingKey] = false
        let recovery = fake.controller()
        #expect(!recovery.isOn)
        recovery.start()
        fake.advance(20)
        recovery.set(true)
        #expect(fake.delays == [10])
        #expect(fake.calls.isEmpty)
        fake.advance(10)
        #expect(fake.calls == ["pipe", "spawn 10", "close 10"])
    }

    @Test func switchOffWritesStopBeforeClosingAndCanRearm() {
        let fake = WatcherFake()
        let recovery = fake.controller()
        recovery.start()
        fake.advance(30)
        fake.calls = []
        recovery.set(false)
        #expect(fake.calls == ["stop\n fd=11", "close 11"])
        #expect(fake.values[CrashRelaunch.settingKey] as? Bool == false)
        recovery.set(false)
        #expect(fake.calls.count == 2)
        recovery.set(true)
        #expect(fake.calls.suffix(3) == ["pipe", "spawn 10", "close 10"])
    }

    @Test func pendingStartDoesNothingAfterSwitchOff() {
        let fake = WatcherFake()
        let recovery = fake.controller()
        recovery.start()
        recovery.set(false)
        fake.advance(30)
        #expect(fake.calls.isEmpty)
    }

    /// Both applicationShouldTerminate and the signal handler call this before cleanup.
    @Test(arguments: ["quit", "signal"])
    func intentionalExitDisarmsAndCannotRearm(_ path: String) {
        let fake = WatcherFake()
        let recovery = fake.controller()
        recovery.start()
        fake.advance(30)
        fake.calls = []
        recovery.stopForTermination()
        #expect(fake.calls == ["stop\n fd=11", "close 11"])
        recovery.start()
        recovery.set(true)
        recovery.stopForTermination()
        #expect(fake.calls.count == 2)
    }

    @Test func terminationBeforeDelayPreventsStart() {
        let fake = WatcherFake()
        let recovery = fake.controller()
        recovery.start()
        recovery.stopForTermination()
        fake.advance(30)
        #expect(fake.calls.isEmpty)
    }

    @Test func spawnFailureClosesBothPipeEnds() {
        let fake = WatcherFake()
        fake.fails = true
        let recovery = fake.controller()
        recovery.start()
        fake.advance(30)
        #expect(fake.calls == ["pipe", "spawn 10", "close 11", "close 10"])
        fake.calls = []
        recovery.stopForTermination()
        #expect(fake.calls.isEmpty)
    }
}
