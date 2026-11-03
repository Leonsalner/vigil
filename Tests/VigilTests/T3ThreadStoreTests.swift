import Foundation
import Testing
@testable import Vigil

@Suite("T3 poll lifecycle")
@MainActor
struct T3ThreadStoreTests {
    @Test("Changing cadence does not start polling before start or after stop", arguments: [false, true])
    func stoppedCadence(afterStop: Bool) async throws {
        let missing = "/tmp/vigil-swarm-t3/missing-\(UUID().uuidString).sqlite"
        let store = ThreadStore(
            database: T3Database(databasePath: missing),
            powerAssertion: PowerAssertionController(operations: .init(
                create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("SleepDisabled 0\n".utf8)) }),
            releaseSleep: ReleaseSleepController(operations: FakeReleaseSleep.inert))
        defer { store.stop() }
        if afterStop { store.stop() }
        store.pollInterval = 0.01
        try await Task.sleep(for: .milliseconds(250))
        #expect(store.health == .unavailable(error: "Initializing..."))
        #expect(store.readProblem == nil)

        // Explicit refresh remains available while stopped.
        store.pollNow()
        for _ in 0..<200 {
            if store.readProblem != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.readProblem == .notFound)
    }
}
