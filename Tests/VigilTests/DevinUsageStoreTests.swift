import Foundation
import Testing
@testable import Vigil
@testable import VigilCLICore

private let devinNow = Date(timeIntervalSince1970: 1_800_000_000)
private let identityStrings = ["Example User", "user@example.com", "digest-example-0001", "team-example-0001", "examplehash"]

private enum DevinProto {
    static func varint(_ value: UInt64) -> [UInt8] {
        var value = value, out: [UInt8] = []
        while value >= 0x80 { out.append(UInt8(value & 0x7f) | 0x80); value >>= 7 }
        return out + [UInt8(value)]
    }
    static func uint(_ field: UInt64, _ value: UInt64) -> [UInt8] { varint(field << 3) + varint(value) }
    static func bytes(_ field: UInt64, _ body: [UInt8]) -> [UInt8] { varint(field << 3 | 2) + varint(UInt64(body.count)) + body }
    static func text(_ field: UInt64, _ text: String) -> [UInt8] { bytes(field, Array(text.utf8)) }
}

/// A synthetic cache file: identity-like fields hold fixture strings only.
private func devinFile(fetchedAt: Date, remaining: UInt64 = 87, reset: Date? = nil) -> Data {
    let fetched = UInt64(fetchedAt.timeIntervalSince1970)
    let resetSecs = UInt64((reset ?? fetchedAt.addingTimeInterval(3 * 86_400)).timeIntervalSince1970)
    let plan = DevinProto.text(3, "team-example-0001") + DevinProto.uint(15, remaining) + DevinProto.uint(16, 98) + DevinProto.uint(18, resetSecs)
    let payload = DevinProto.text(1, "Example User") + DevinProto.text(2, "user@example.com") + DevinProto.bytes(13, plan)
    let body = Data(payload).base64EncodedString()
    return Data(#"{"version":1,"identity_digest":"digest-example-0001","fetched_at_secs":\#(fetched),"payload":"\#(body)"}"#.utf8)
}

private func weekly(_ fetchedAt: Date, used: Double = 13, reset: Date?) -> UsageWindow {
    UsageWindow(durationMinutes: 10_080, usedPercent: used, resetsAt: reset, observedAt: fetchedAt)
}

private func reading(_ fetchedAt: Date, used: Double = 13, reset: Date?? = .none) -> DevinUsageReading {
    let resetsAt = reset ?? fetchedAt.addingTimeInterval(3 * 86_400)
    return DevinUsageReading(fetchedAt: fetchedAt, weekly: weekly(fetchedAt, used: used, reset: resetsAt), weeklyReported: true)
}

private final class DevinWall: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date = devinNow) { self.date = date }
    func now() -> Date { lock.withLock { date } }
    func set(_ value: Date) { lock.withLock { date = value } }
}

private final class DevinTicks: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ContinuousClock.now
    func now() -> ContinuousClock.Instant { lock.withLock { value } }
    func advance(_ seconds: Int) { lock.withLock { value += .seconds(seconds) } }
}

/// Answers each store read from a queue (the last answer repeats) and counts reads.
private final class DevinOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [DevinUsageOutcome]
    private var reads = 0
    init(_ queue: [DevinUsageOutcome]) { self.queue = queue }
    func next(_ now: Date) -> DevinUsageOutcome {
        lock.withLock {
            reads += 1
            return queue.count > 1 ? queue.removeFirst() : queue[0]
        }
    }
    func push(_ outcome: DevinUsageOutcome) { lock.withLock { queue = [outcome] } }
    var count: Int { lock.withLock { reads } }
}

private enum DevinTestEvent: Equatable {
    case probe, read(Date), cancelled, termination
}

private final class DevinTestTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [DevinTestEvent] = []

    func append(_ event: DevinTestEvent) { lock.withLock { recorded.append(event) } }
    var events: [DevinTestEvent] { lock.withLock { recorded } }
}

@MainActor
private final class DevinProbeGate {
    private var continuation: CheckedContinuation<Void, Never>?

    var isWaiting: Bool { continuation != nil }

    func wait() async { await withCheckedContinuation { continuation = $0 } }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

/// Counts file reads behind a real `DevinUsageReader` on a temporary home.
private final class DevinFileReads: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    func read(_ directory: Int32, _ name: String) throws -> Data {
        lock.withLock { reads += 1 }
        return try DevinUsageReader.readBounded(directory, name)
    }
    var count: Int { lock.withLock { reads } }
}

private struct DevinHome {
    let root: URL
    var home: URL { root.appendingPathComponent("home") }
    var folder: URL { DevinUsageReader.folder(userHome: home) }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-devin-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func write(_ data: Data, hash: String = "examplehash") throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent("user_status.\(hash).bin"))
    }
    var cacheURL: URL { root.appendingPathComponent("last-usage.json") }
    @MainActor func history(_ wall: DevinWall) -> QuotaHistory {
        let usage = UsageHistory(directory: root.appendingPathComponent("history"), now: wall.now)
        return QuotaHistory(fileURL: root.appendingPathComponent("quota-history.json"), now: wall.now, usage: usage)
    }
}

private final class DevinStorage: SettingsStorage {
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

/// A real reader on a temporary home, resolved against the test's wall clock.
@MainActor
private func fileStore(_ home: DevinHome, wall: DevinWall = DevinWall(), files: DevinFileReads? = nil,
                       history: QuotaHistory? = nil, lastUsage: LastUsageCache? = nil) -> DevinUsageStore {
    let reader = files.map { DevinUsageReader(userHome: home.home, readFile: $0.read) } ?? DevinUsageReader(userHome: home.home)
    return DevinUsageStore(wallClock: wall.now, read: { await reader.read(now: $0) }, clearCache: { await reader.clearCache() },
                           history: history, lastUsage: lastUsage)
}

@MainActor
private func inertCodex() -> CodexUsageStore {
    let codex = CodexUsageStore(clock: { .now }, wallClock: { devinNow }, probe: { _ in throw CodexUsageError.timedOut }, homeCheck: { _ in false })
    codex.setEnabled(false, for: .codex)
    codex.setCodex2Enabled(false)
    return codex
}

@MainActor
private func inertThreads() -> ThreadStore {
    ThreadStore(database: T3Database(databasePath: "/dev/null/devin-test"),
                powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
                batteryMonitor: BatteryMonitor(reader: { nil }))
}

@Suite("Devin store", .serialized)
@MainActor
struct DevinUsageStoreTests {
    private func wait(_ condition: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(condition())
    }

    private func settle(_ store: DevinUsageStore) async { await wait { !store.row.isRefreshing } }

    @Test("Off by default; turning on reads at once without any child process")
    func offByDefault() async throws {
        let home = try DevinHome(); defer { home.remove() }
        try home.write(devinFile(fetchedAt: devinNow.addingTimeInterval(-60)))
        let files = DevinFileReads()
        let store = fileStore(home, files: files)
        let storage = DevinStorage(), threads = inertThreads(), codex = inertCodex()
        let claude = ClaudeUsageStore(clock: { .now }, probe: { throw ClaudeUsageError.timedOut })
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude, devinStore: store)
        defer { store.stop(); threads.stop() }
        #expect(!settings.devinEnabled && !store.isEnabled && store.availability == .notSetUp)
        #expect(!settings.enabledAccounts.contains(.devin) && SettingsStore.Key.all.contains("devinEnabled"))
        #expect(!settings.menuBarLimits.keys.contains { $0.account == .devin })
        store.start(scheduleTimer: false)
        #expect(!store.requestRefresh() && files.count == 0 && store.row == DevinUsageRow())
        #expect(MenuBarInputAdapter.input(threads: threads, codex: codex, claude: claude, settings: settings, now: devinNow).devin.phase == .notSetUp)
        settings.usageCadence = 900
        #expect(store.cadence == 900)

        settings.devinEnabled = true
        await wait { store.row.reading != nil }
        #expect(storage.values["devinEnabled"] as? Bool == true && settings.isEnabled(.devin))
        #expect(files.count == 1 && store.availability == .present)
        #expect(store.row.reading?.weekly?.usedPercent == 13 && store.row.reading?.fetchedAt == devinNow.addingTimeInterval(-60))
        settings.devinEnabled = false
        #expect(storage.values["devinEnabled"] as? Bool == false && store.row == DevinUsageRow() && store.availability == .notSetUp)
    }

    @Test("Reads follow the usage cadence, panel and manual requests, and wake; Devin participates in unified refresh")
    func cadenceAndRequests() async {
        let ticks = DevinTicks(), outcomes = DevinOutcomes([.reading(reading(devinNow.addingTimeInterval(-60)))])
        let store = DevinUsageStore(clock: ticks.now, wallClock: { devinNow }, read: outcomes.next)
        let codex = inertCodex()
        defer { store.stop() }
        #expect(UsageRefresh.allOff(codex: codex, claude: [], devin: store))
        #expect(!UsageRefresh.hasVisibleSource(codex: codex, claude: [], devin: store))
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        #expect(outcomes.count == 1)
        #expect(!UsageRefresh.allOff(codex: codex, claude: [], devin: store) && UsageRefresh.allOff(codex: codex, claude: []))
        #expect(UsageRefresh.hasVisibleSource(codex: codex, claude: [], devin: store))
        #expect(UsageRefresh.disabledReason(codex: codex, claude: [], devin: store) != UsageRefresh.allOffReason)

        ticks.advance(299); store.refreshIfDue()
        #expect(outcomes.count == 1)
        ticks.advance(1); store.refreshIfDue()
        await settle(store)
        #expect(outcomes.count == 2)
        store.cadence = 600
        ticks.advance(300); store.refreshIfDue()
        #expect(outcomes.count == 2)

        // Panel open and the unified control, then manual, Check Again and wake: no cooldown.
        #expect(UsageRefresh.userInitiated(codex: codex, claude: [], devin: store))
        await settle(store)
        #expect(store.requestRefresh())
        await settle(store)
        UsageRefresh.checkAgain(codex: codex, claude: [], devin: store)
        await settle(store)
        store.handleWake()
        await settle(store)
        #expect(outcomes.count == 6)
        #expect(UsageRefresh.canRefresh(codex: codex, claude: [], devin: store))
        #expect(UsageRefresh.disabledReason(codex: codex, claude: [], devin: store) == nil)
        #expect(UsageRefresh.refreshIfAllowed(codex: codex, claude: [], devin: store))
        #expect(UsageRefresh.isRefreshing(codex: codex, claude: [], devin: store))
        #expect(UsageRefresh.disabledReason(codex: codex, claude: [], devin: store) == "Refreshing")
        #expect(!UsageRefresh.canRefresh(codex: codex, claude: []) && !UsageRefresh.isRefreshing(codex: codex, claude: []))
        #expect(!UsageRefresh.refreshIfAllowed(codex: codex, claude: [], devin: store))
        await settle(store)
        #expect(outcomes.count == 7)
    }

    @Test("Age comes from fetched_at; over one hour is last known")
    func ageAndLastKnown() async {
        let wall = DevinWall(), fetched = devinNow.addingTimeInterval(-120)
        let outcomes = DevinOutcomes([.reading(reading(fetched))])
        let store = DevinUsageStore(wallClock: wall.now, read: outcomes.next)
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        #expect(store.age(at: devinNow) == 120 && store.age() == 120)
        #expect(!store.isAccountStale(at: devinNow))
        let current = fetched.addingTimeInterval(3_600)
        #expect(!store.isAccountStale(at: current) && !MenuBarInputAdapter.account(store, nickname: nil, now: current).isDegraded)
        let old = fetched.addingTimeInterval(3_601)
        let input = MenuBarInputAdapter.account(store, nickname: nil, now: old)
        #expect(store.isAccountStale(at: old) && input.accountStale && input.isDegraded)
        #expect(input.age == 3_601 && input.receivedAt == fetched && input.windows.map(\.kind) == [.weekly])

        // A read error keeps the young reading visible, but as last known (D4).
        outcomes.push(.failed(.unrecognized))
        #expect(store.requestRefresh())
        await settle(store)
        #expect(store.row.reading?.fetchedAt == fetched && store.row.failure == .unrecognized)
        #expect(store.isAccountStale(at: devinNow))
        #expect(MenuBarInputAdapter.account(store, nickname: nil, now: devinNow).failure == "Devin usage format not recognized")
        outcomes.push(.reading(reading(fetched)))
        #expect(store.requestRefresh())
        await settle(store)
        #expect(store.row.failure == nil && !store.isAccountStale(at: devinNow))
    }

    @Test("Startup probes before reading, fresh readings bypass probes, and failures throttle attempts")
    func probeOrderAndThrottle() async {
        let ticks = DevinTicks(), wall = DevinWall(), trace = DevinTestTrace()
        let store = DevinUsageStore(clock: ticks.now, wallClock: wall.now, read: { now in
            trace.append(.read(now))
            return .reading(reading(devinNow))
        }, probe: {
            trace.append(.probe)
            wall.set(devinNow.addingTimeInterval(1))
            throw ProbeProcess.Failure.childExited
        })
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        let afterProbe = devinNow.addingTimeInterval(1)
        #expect(trace.events == [.probe, .read(afterProbe)])
        #expect(store.row.reading?.fetchedAt == devinNow && store.row.failure == nil)

        // The minute-old attempt permits a probe, but the currently displayed reading is young.
        ticks.advance(60)
        #expect(store.requestRefresh())
        await settle(store)
        #expect(trace.events == [.probe, .read(afterProbe), .read(afterProbe)])

        wall.set(devinNow.addingTimeInterval(60))
        store.handleWake()
        await settle(store)
        #expect(trace.events.suffix(2) == [.probe, .read(afterProbe)])

        // Re-enable clears the row while preserving the previous failed attempt's throttle.
        wall.set(devinNow.addingTimeInterval(600))
        ticks.advance(59)
        let beforeRestart = trace.events.count
        store.setEnabled(false)
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        #expect(Array(trace.events.dropFirst(beforeRestart)) == [.read(devinNow.addingTimeInterval(600))])

        let beforeAutomatic = trace.events.count
        ticks.advance(299)
        store.refreshIfDue()
        #expect(store.row.isRefreshing == false)
        ticks.advance(1)
        store.refreshIfDue()
        await settle(store)
        #expect(Array(trace.events.dropFirst(beforeAutomatic)) == [.probe, .read(afterProbe)])
        #expect(store.row.reading?.fetchedAt == devinNow)
    }

    @Test("Probe success with an unchanged cache keeps the reading; a failed probe still reads", arguments: [false, true])
    func refreshKeepsLastKnownData(_ fails: Bool) async {
        let ticks = DevinTicks(), trace = DevinTestTrace()
        let original = reading(devinNow.addingTimeInterval(-120))
        let outcomes = DevinOutcomes([.reading(original)])
        let store = DevinUsageStore(clock: ticks.now, wallClock: { devinNow }, read: outcomes.next, probe: {
            trace.append(.probe)
            if fails { throw ProbeProcess.Failure.childExited }
        })
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)

        ticks.advance(60)
        if fails { outcomes.push(.failed(.unreadable)) }
        #expect(store.requestRefresh())
        await settle(store)
        #expect(trace.events == [.probe, .probe] && outcomes.count == 2)
        #expect(store.row.reading == original)
        #expect(store.row.failure == (fails ? .unreadable : nil))
    }

    @Test("Restart waits for the cancelled probe to finish, and termination prevents late reads")
    func cancelRestartAndTerminate() async {
        let ticks = DevinTicks(), trace = DevinTestTrace(), gate = DevinProbeGate()
        let store = DevinUsageStore(clock: ticks.now, read: { now in
            trace.append(.read(now))
            return .noReading
        }, probe: {
            trace.append(.probe)
            await gate.wait()
            if Task.isCancelled { trace.append(.cancelled) }
        }, terminationCleanup: { trace.append(.termination) })
        defer { store.stop(); gate.release() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await wait { gate.isWaiting }
        ticks.advance(60)
        store.setEnabled(false)
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        #expect(store.row.isRefreshing)
        #expect(store.requestRefresh() == false)
        gate.release()
        await wait { gate.isWaiting && trace.events.count >= 3 }
        #expect(trace.events == [.probe, .cancelled, .probe])

        store.stopForTermination()
        #expect(trace.events == [.probe, .cancelled, .probe, .termination])
        #expect(store.row.isRefreshing == false && store.requestRefresh() == false)
        store.start(scheduleTimer: false)
        gate.release()
        await wait { trace.events.last == .cancelled }
        #expect(trace.events == [.probe, .cancelled, .probe, .termination, .cancelled])
        #expect(store.row == DevinUsageRow() && store.canRequestRefresh == false)
    }

    @Test("A degraded reading stays degraded when the cache folder or its last file goes away")
    func degradedThroughMissingSource() async {
        for missing in [DevinUsageOutcome.notSetUp, .noReading] {
            let fetched = devinNow.addingTimeInterval(-120)
            let outcomes = DevinOutcomes([.reading(reading(fetched))])
            let store = DevinUsageStore(wallClock: { devinNow }, read: outcomes.next)
            defer { store.stop() }
            store.setEnabled(true)
            store.start(scheduleTimer: false)
            await settle(store)
            outcomes.push(.failed(.unreadable))
            #expect(store.requestRefresh())
            await settle(store)
            outcomes.push(missing)
            #expect(store.requestRefresh())
            await settle(store)
            #expect(store.row.reading?.fetchedAt == fetched && store.isAccountStale(at: devinNow), "\(missing)")
            #expect(MenuBarInputAdapter.account(store, nickname: nil, now: devinNow).isDegraded)
            #expect(DevinStatus.resolve(store, enabled: true, detected: nil, now: devinNow)?.warning == true)
        }
    }

    @Test("A passed weekly reset drops the value on tick and says reset since the last reading")
    func spentReset() async throws {
        let wall = DevinWall(), fetched = devinNow.addingTimeInterval(-7_200), reset = devinNow.addingTimeInterval(600)
        let outcomes = DevinOutcomes([.reading(reading(fetched, used: 40, reset: reset))])
        let store = DevinUsageStore(wallClock: wall.now, read: outcomes.next)
        let codex = inertCodex()
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        #expect(store.liveWindow(at: devinNow)?.usedPercent == 40 && !store.isSpent(at: devinNow))
        // No read between: only the presentation time moves past the reset.
        #expect(store.liveWindow(at: reset) == nil && store.isSpent(at: reset))
        #expect(store.row.reading?.fetchedAt == fetched && store.age(at: reset) == 7_800)
        let input = MenuBarInputAdapter.account(store, nickname: nil, now: reset)
        #expect(input.windows.isEmpty && input.receivedAt == fetched && input.age == 7_800)
        wall.set(reset)
        let service = CLIService(threads: nil, codex: codex, claude: [], devin: store, accountFolders: { [:] },
                                 t3SettingsURL: URL(fileURLWithPath: "/dev/null/settings"), now: { reset })
        let devin = try #require(service.limits().accounts.last)
        #expect(devin.id == "devin" && devin.windows.isEmpty && devin.status == .cached)
        #expect(devin.error == "Weekly reset since the last Devin reading" && devin.ageSeconds == 7_800)

        // Without a reported reset the value lasts 7 days from fetched_at.
        let open = devinNow.addingTimeInterval(-60)
        outcomes.push(.reading(reading(open, reset: .some(nil))))
        #expect(store.requestRefresh())
        await settle(store)
        #expect(store.liveWindow(at: open.addingTimeInterval(7 * 86_400 - 1)) != nil)
        let expiry = open.addingTimeInterval(7 * 86_400)
        #expect(store.liveWindow(at: expiry) == nil && store.isSpent(at: expiry))
        #expect(MenuBarInputAdapter.account(store, nickname: nil, now: expiry).missingWindowReason == "reading expired after 7 days")
        let expiredService = CLIService(threads: nil, codex: codex, claude: [], devin: store, accountFolders: { [:] },
                                        t3SettingsURL: URL(fileURLWithPath: "/dev/null/settings"), now: { expiry })
        #expect(expiredService.limits().accounts.last?.error == "Last Devin reading expired after 7 days")
    }

    @Test("Turning Devin off before its scheduled read starts does not open the cache")
    func disableBeforeRead() async {
        let outcomes = DevinOutcomes([.reading(reading(devinNow))])
        let store = DevinUsageStore(read: outcomes.next)
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        store.setEnabled(false)
        // Drain an enabled read after the cancelled task and its clear have had a chance to run.
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        #expect(outcomes.count == 1)
        store.setEnabled(false)
    }

    @Test("Only readings first seen within 10 minutes enter history, once each")
    func historyGuard() async throws {
        let home = try DevinHome(); defer { home.remove() }
        let wall = DevinWall()
        let history = home.history(wall)
        let usage = try #require(history.usage)
        let outcomes = DevinOutcomes([.reading(reading(devinNow.addingTimeInterval(-900)))])
        let store = DevinUsageStore(wallClock: wall.now, read: outcomes.next, history: history)
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        let key = DevinUsageStore.historyKey
        #expect(key == QuotaKey(provider: "devin", slot: "devin", durationMinutes: 10_080))
        #expect(history.samples(for: key).isEmpty)

        func read(_ outcome: DevinUsageOutcome) async {
            outcomes.push(outcome)
            #expect(store.requestRefresh())
            await settle(store)
        }
        let first = devinNow.addingTimeInterval(-300)
        await read(.reading(reading(first)))
        #expect(history.samples(for: key).map(\.observedAt) == [first])
        #expect(usage.observations(for: key).count == 1)
        // The same file again, a missing reset and an unreported weekly never train.
        await read(.reading(reading(first)))
        await read(.reading(reading(devinNow.addingTimeInterval(-200), reset: .some(nil))))
        await read(.reading(DevinUsageReading(fetchedAt: devinNow.addingTimeInterval(-100), weekly: nil, weeklyReported: false)))
        #expect(history.samples(for: key).count == 1 && usage.observations(for: key).count == 1)
        // A reading first seen within 10 minutes trains once, even when seen again later.
        let second = devinNow.addingTimeInterval(-30)
        await read(.reading(reading(second, used: 15)))
        wall.set(devinNow.addingTimeInterval(300))
        await read(.reading(reading(second, used: 15)))
        #expect(history.samples(for: key).map(\.observedAt) == [first, second])
        #expect(usage.observations(for: key).map(\.used) == [13, 15])
    }

    @Test("CU1 keeps one weekly window at fetched_at and nothing else")
    func lastUsageEntry() async throws {
        let home = try DevinHome(); defer { home.remove() }
        let fetched = devinNow.addingTimeInterval(-60), reset = devinNow.addingTimeInterval(2 * 86_400)
        try home.write(devinFile(fetchedAt: fetched, remaining: 89, reset: reset))
        let store = fileStore(home, lastUsage: LastUsageCache(fileURL: home.cacheURL))
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        let data = try Data(contentsOf: home.cacheURL)
        let file = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entry = try #require((file["accounts"] as? [String: Any])?["devin"] as? [String: Any])
        #expect((file["accounts"] as? [String: Any])?.count == 1)
        #expect(Set(entry.keys) == ["receivedAt", "windows"])
        #expect(entry["receivedAt"] as? Double == fetched.timeIntervalSinceReferenceDate)
        let windows = try #require(entry["windows"] as? [[String: Any]])
        #expect(windows.count == 1)
        #expect(Set(windows[0].keys) == ["kind", "durationMinutes", "usedPercent", "resetsAt", "observedAt"])
        #expect(windows[0]["kind"] as? String == "weekly" && windows[0]["durationMinutes"] as? Int == 10_080)
        #expect(windows[0]["usedPercent"] as? Double == 11 && windows[0]["resetsAt"] as? Double == reset.timeIntervalSinceReferenceDate)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!identityStrings.contains { text.contains($0) } && !text.contains("user_status") && !text.contains("payload"))
        let report = try #require(CachedLimits.report(cacheURL: home.cacheURL, now: devinNow, t3Instances: nil))
        let devin = try #require(report.accounts.last)
        #expect(devin.id == "devin" && devin.status == .cached && devin.ageSeconds == 60)
        #expect(devin.windows.map(\.kind) == ["weekly"] && devin.windows.first?.usedPercent == 11)

        // An unreported weekly removes the entry.
        try home.write(Data(#"{"version":1,"fetched_at_secs":\#(Int(devinNow.timeIntervalSince1970)),"payload":"\#(Data(DevinProto.bytes(13, [])).base64EncodedString())"}"#.utf8), hash: "examplehash2")
        #expect(store.requestRefresh())
        await settle(store)
        #expect(store.row.reading?.weeklyReported == false)
        #expect(LastUsageCache(fileURL: home.cacheURL).entry(for: "devin") == nil)
    }

    @Test("The app never seeds Devin from CU1; turning Devin off removes its entry and clears reader cache")
    func noSeedAndDisable() async throws {
        let home = try DevinHome(); defer { home.remove() }
        let cache = LastUsageCache(fileURL: home.cacheURL)
        let cached = weekly(devinNow.addingTimeInterval(-600), used: 50, reset: devinNow.addingTimeInterval(86_400))
        cache.save(.init(receivedAt: cached.observedAt, windows: [.init(.weekly, cached)]), for: "devin")
        let files = DevinFileReads()
        let store = fileStore(home, files: files, lastUsage: cache)
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        #expect(store.row.reading == nil && store.availability == .notSetUp && store.setup.folderExists == false)
        #expect(MenuBarInputAdapter.account(store, nickname: nil, now: devinNow).windows.isEmpty)

        try home.write(devinFile(fetchedAt: devinNow.addingTimeInterval(-60)))
        #expect(store.requestRefresh())
        await settle(store)
        #expect(store.row.reading?.weekly?.usedPercent == 13 && files.count == 1)
        #expect(store.requestRefresh())
        await settle(store)
        #expect(files.count == 1)
        #expect(LastUsageCache(fileURL: home.cacheURL).entry(for: "devin")?.windows.first?.usedPercent == 13)

        store.setEnabled(false)
        #expect(cache.entry(for: "devin") == nil && LastUsageCache(fileURL: home.cacheURL).entry(for: "devin") == nil)
        #expect(store.row == DevinUsageRow() && store.setup == .init())
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await wait { store.row.reading != nil }
        #expect(files.count == 2)
    }

    @Test("Clear Devin history removes only Devin streams")
    func clearHistory() async throws {
        let home = try DevinHome(); defer { home.remove() }
        let wall = DevinWall()
        let history = home.history(wall)
        let usage = try #require(history.usage)
        let codexKey = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 10_080)
        history.record(weekly(devinNow.addingTimeInterval(-120), used: 30, reset: devinNow.addingTimeInterval(86_400)), for: codexKey)
        let fetched = devinNow.addingTimeInterval(-60)
        let outcomes = DevinOutcomes([.reading(reading(fetched))])
        let store = DevinUsageStore(wallClock: wall.now, read: outcomes.next, history: history)
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        let key = DevinUsageStore.historyKey
        #expect(history.samples(for: key).count == 1 && usage.observations(for: key).count == 1)
        store.clearHistory()
        #expect(history.samples(for: key).isEmpty && usage.observations(for: key).isEmpty)
        #expect(history.samples(for: codexKey).count == 1 && usage.observations(for: codexKey).count == 1)
        #expect(store.row.reading != nil)

        // The newest cache file disappears and then comes back. Never re-teach a cleared reading.
        let older = fetched.addingTimeInterval(-60)
        for candidate in [older, fetched] {
            outcomes.push(.reading(reading(candidate)))
            #expect(store.requestRefresh())
            await settle(store)
            #expect(store.row.reading?.fetchedAt == candidate)
            #expect(history.samples(for: key).isEmpty && usage.observations(for: key).isEmpty)
        }
    }

    @Test("Devin status lines match the copy table")
    func statusCopy() async {
        func status(enabled: Bool = true, detected: Bool? = nil, folder: Bool? = true, failure: DevinUsageError? = nil, noReading: Bool = false,
                    reading: DevinUsageReading? = nil, spent: Bool = false, refreshing: Bool = false, age: TimeInterval? = nil) -> (text: String, warning: Bool)? {
            DevinStatus.resolve(enabled: enabled, detected: detected, folderExists: folder, failure: failure, noReading: noReading,
                                reading: reading, spent: spent, isRefreshing: refreshing, age: age)
        }
        let fetched = devinNow.addingTimeInterval(-3 * 3_600)
        #expect(status(enabled: false, detected: true)?.text == "Found" && status(enabled: false, detected: false)?.text == "Not found")
        #expect(status(enabled: false, reading: reading(fetched)) == nil)
        #expect(status(folder: false)?.text == "Not set up")
        #expect(status(noReading: true)?.text == "No Devin usage yet")
        for (error, text) in [(DevinUsageError.unrecognized, "Devin usage format not recognized"), (.unreadable, "Devin usage cache could not be read")] {
            #expect(status(failure: error, reading: reading(fetched), age: 3 * 3_600)?.text == text && status(failure: error)?.warning == true)
        }
        let notReported = DevinUsageReading(fetchedAt: fetched, weekly: nil, weeklyReported: false)
        #expect(status(reading: notReported, age: 3 * 3_600)?.text == "Weekly usage not reported · updated 3h ago")
        #expect(status(reading: reading(fetched), spent: true, age: 2 * 86_400)?.text == "Weekly reset since the last Devin reading · updated 2d ago")
        #expect(status(reading: reading(fetched, reset: .some(nil)), spent: true, age: 8 * 86_400)?.text == "Last Devin reading expired after 7 days · updated 8d ago")
        #expect(status(reading: reading(fetched), age: 3 * 3_600).map { [$0.text: $0.warning] } == ["OK · updated 3h ago": false])
        #expect(status(refreshing: true)?.text == "Reading usage…" && status() == nil)
        #expect(DevinStatus.caption(age: 3 * 3_600) == "Updated 3h ago")
        #expect(DevinStatus.footnote == "Vigil tries to refresh usage through the Devin CLI, then reads the last saved value. The age shows when Devin last updated it.")

        // The store-backed status and menu-bar reason follow the same now.
        let reset = devinNow.addingTimeInterval(600)
        let store = DevinUsageStore(wallClock: { devinNow }, read: { _ in .reading(reading(fetched, used: 40, reset: reset)) })
        defer { store.stop() }
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        await settle(store)
        #expect(DevinStatus.resolve(store, enabled: true, detected: nil, now: devinNow)?.text == "OK · updated 3h ago")
        #expect(MenuBarInputAdapter.account(store, nickname: nil, now: devinNow).missingWindowReason == nil)
        let later = reset.addingTimeInterval(2 * 86_400)
        #expect(DevinStatus.resolve(store, enabled: true, detected: nil, now: later)?.text
            == "Weekly reset since the last Devin reading · updated \(UsageFormat.age(later.timeIntervalSince(fetched))) ago")
        let spent = MenuBarInputAdapter.account(store, nickname: nil, now: later)
        #expect(spent.windows.isEmpty && spent.missingWindowReason == "weekly reset since last reading")
    }
}
