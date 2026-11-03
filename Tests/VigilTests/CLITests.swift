import Darwin
import Foundation
import Testing
@testable import Vigil
@testable import VigilCLICore

/// A short temp folder: socket paths are limited to 104 bytes.
private func shortTempDir() throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/vigil-swarm-cli/vgl-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let fixtureNow = Date(timeIntervalSince1970: 1_800_000_000)

private func permissions(_ path: String) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
}

@Suite("CLI socket")
struct CLISocketTests {
    @Test("A request round-trips over the socket; folder 0700, socket 0600")
    func roundTrip() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Vigil/vigil.sock")
        let server = CLISocketServer(socketURL: url) { request in
            CLIResponse(refresh: RefreshReport(started: [request.account ?? "all"], skipped: []))
        }
        try server.start()
        defer { server.stop() }
        #expect(permissions(url.deletingLastPathComponent().path) == 0o700)
        #expect(permissions(url.path) == 0o600)
        let response = try CLISocketClient(socketURL: url).send(CLIRequest(.refresh, account: "codex2"))
        #expect(response.refresh?.started == ["codex2"])
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("A peer with another uid is not answered")
    func uidCheck() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("vigil.sock")
        let server = CLISocketServer(socketURL: url, allowedUID: getuid() &+ 1) { _ in CLIResponse(error: "should not answer") }
        try server.start()
        defer { server.stop() }
        #expect(throws: CLIClientError.refused) { try CLISocketClient(socketURL: url).send(CLIRequest(.status)) }
    }

    @Test("A server that accepts and never answers times out as a failure, not a refusal")
    func stalledServer() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("vigil.sock")
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let bytes = Array(url.path.utf8)
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0 && listen(listener, 1) == 0)
        let client = CLISocketClient(socketURL: url, timeoutSeconds: 1)
        #expect(throws: CLIClientError.failed("Vigil didn't answer in time")) { try client.send(CLIRequest(.status)) }
    }

    @Test("Socket lines accept the size limit and reject a longer newline-terminated line")
    func lineSizeLimit() throws {
        for size in [CLISocket.maxLine, CLISocket.maxLine + 1] {
            var pair: [Int32] = [0, 0]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            let reader = pair[0], writer = pair[1]
            defer { close(reader) }
            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                var data = Data(repeating: 0x61, count: size)
                data.append(0x0A)
                _ = CLISocket.writeAll(writer, data)
                close(writer)
                finished.signal()
            }
            let line = CLISocket.readLine(reader)
            #expect(line?.count == (size == CLISocket.maxLine ? size : nil))
            finished.wait()
        }
    }

    @Test("No socket reads as not running")
    func absentSocket() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: CLIClientError.notRunning) {
            try CLISocketClient(socketURL: dir.appendingPathComponent("vigil.sock")).send(CLIRequest(.limits))
        }
    }

    @Test("A stale socket is replaced; a regular file at the path is never removed")
    func staleAndOccupied() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("vigil.sock")
        // Leave a socket file with no listener behind.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let bytes = Array(url.path.utf8)
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        close(fd)
        let server = CLISocketServer(socketURL: url) { _ in CLIResponse(status: nil) }
        try server.start()
        // A second server sees the live one and leaves it alone.
        #expect(throws: CLIServerError.alreadyListening) { try CLISocketServer(socketURL: url) { _ in CLIResponse() }.start() }
        server.stop()

        try Data("keep".utf8).write(to: url)
        #expect(throws: CLIServerError.pathOccupied) { try CLISocketServer(socketURL: url) { _ in CLIResponse() }.start() }
        #expect(try String(contentsOf: url, encoding: .utf8) == "keep")
    }
}

@MainActor
@Suite("CLI service")
struct CLIServiceTests {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var instant = ContinuousClock().now
        func now() -> ContinuousClock.Instant { lock.withLock { instant } }
        func advance(_ seconds: Int) { lock.withLock { instant += .seconds(seconds) } }
    }

    final class Fails: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var on: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    nonisolated static func codexSnapshot() -> CodexUsageSnapshot {
        CodexUsageSnapshot(
            limitID: "codex",
            fiveHour: UsageWindow(durationMinutes: 300, usedPercent: 42, resetsAt: fixtureNow.addingTimeInterval(7_800), observedAt: fixtureNow),
            weekly: UsageWindow(durationMinutes: 10_080, usedPercent: 17, resetsAt: fixtureNow.addingTimeInterval(200_000), observedAt: fixtureNow),
            email: "secret.person@example.test", accountID: "acct-SECRET-123", receivedAt: fixtureNow,
            bankedResets: BankedResets(count: 1, available: [BankedReset(expiry: nil, id: "credit-SECRET")])
        )
    }

    nonisolated static func claudeReading() -> ClaudeUsageReading {
        ClaudeUsageReading(
            fiveHour: .value(UsageWindow(durationMinutes: 300, usedPercent: 8, resetsAt: fixtureNow.addingTimeInterval(3_600), observedAt: fixtureNow)),
            weekly: .value(UsageWindow(durationMinutes: 10_080, usedPercent: 61, resetsAt: fixtureNow.addingTimeInterval(90_000), observedAt: fixtureNow)),
            modelScoped: [ClaudeModelWindow(id: "fable", displayName: "Fable",
                                            window: UsageWindow(durationMinutes: 10_080, usedPercent: 30, resetsAt: fixtureNow.addingTimeInterval(90_000), observedAt: fixtureNow))],
            legacyModels: [:],
            account: ClaudeAccountInfo(email: "secret.person@example.test", organization: "Org SECRET", apiProvider: "firstParty"),
            subscriptionType: "max", receivedAt: fixtureNow, claudeVersion: "2.1.300"
        )
    }

    struct Fixture {
        let clock: Clock
        let fails: Fails
        let codex: CodexUsageStore
        let claude: ClaudeUsageStore
        let claude2: ClaudeUsageStore
        let service: CLIService
    }

    func fixture(settingsURL: URL = URL(fileURLWithPath: "/nonexistent/settings.json"), snapshot: CodexUsageSnapshot? = nil, history: QuotaHistory? = nil) async throws -> Fixture {
        let clock = Clock(), fails = Fails()
        let codex = CodexUsageStore(clock: clock.now, wallClock: { fixtureNow.addingTimeInterval(60) }, probe: { _ in
            if fails.on { throw CodexUsageError.timedOut }
            return snapshot ?? Self.codexSnapshot()
        }, history: history)
        let claude = ClaudeUsageStore(clock: clock.now, wallClock: { fixtureNow.addingTimeInterval(60) }, probe: {
            if fails.on { throw ClaudeUsageError.timedOut }
            return Self.claudeReading()
        })
        let claude2 = ClaudeUsageStore(account: .claude2, clock: clock.now, probe: { Self.claudeReading() })
        let service = CLIService(
            threads: nil, codex: codex, claude: [claude, claude2],
            accountFolders: { T3Instances.defaultFolders(userHome: URL(fileURLWithPath: "/Users/fixture")) },
            t3SettingsURL: settingsURL, userHome: URL(fileURLWithPath: "/Users/fixture"),
            now: { fixtureNow.addingTimeInterval(60) }
        )
        codex.start(scheduleTimer: false)
        claude.start(scheduleTimer: false)
        try await waitUntil { !codex.isRefreshingAny && !claude.row.isRefreshing && codex.row(for: .codex2).snapshot != nil }
        return Fixture(clock: clock, fails: fails, codex: codex, claude: claude, claude2: claude2, service: service)
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        try #require(condition())
    }

    @Test("A retained window in a fresh account has unknown pace; store history feeds fresh windows")
    func retainedPace() async throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = QuotaHistory(fileURL: dir.appendingPathComponent("history.json"), now: { fixtureNow })
        let base = Self.codexSnapshot()
        let snapshot = CodexUsageSnapshot(limitID: base.limitID, fiveHour: base.fiveHour,
            weekly: UsageWindow(durationMinutes: 10_080, usedPercent: 17,
                resetsAt: fixtureNow.addingTimeInterval(200_000), observedAt: fixtureNow.addingTimeInterval(-60)),
            email: base.email, accountID: base.accountID, receivedAt: fixtureNow)
        let earlier = UsageWindow(durationMinutes: 300, usedPercent: 20,
            resetsAt: snapshot.fiveHour?.resetsAt, observedAt: fixtureNow.addingTimeInterval(-3_600))
        history.record(earlier, for: QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300))
        let f = try await fixture(snapshot: snapshot, history: history)
        let report = f.service.limits()
        let windows = report.accounts[0].windows
        #expect(!f.codex.isAccountStale(.codex))
        #expect(windows[1].pace?.position == .unknown)
        #expect(windows[1].pace?.average.state == .unavailable)
        let w = try #require(snapshot.fiveHour)
        let expected = CLIService.pace(w, fresh: true, now: fixtureNow.addingTimeInterval(60),
            evidence: history.evidence(for: QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300), window: w))
        #expect(windows[0].pace == expected)
        #expect(windows[0].pace?.recent.state != .collecting)
    }

    @Test("Learned forecasts reach JSON only for fresh windows, as the forecaster made them")
    func learnedForecast() async throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let usage = UsageHistory(directory: dir, now: { fixtureNow.addingTimeInterval(60) })
        let forecaster = QuotaForecaster(usage: usage, now: { fixtureNow.addingTimeInterval(60) })
        let history = QuotaHistory(fileURL: dir.appendingPathComponent("history.json"), now: { fixtureNow.addingTimeInterval(60) },
                                   usage: usage, forecaster: forecaster)
        let base = Self.codexSnapshot()
        let snapshot = CodexUsageSnapshot(limitID: base.limitID, fiveHour: base.fiveHour,
            weekly: UsageWindow(durationMinutes: 10_080, usedPercent: 17,
                resetsAt: fixtureNow.addingTimeInterval(200_000), observedAt: fixtureNow.addingTimeInterval(-60)),
            email: base.email, accountID: base.accountID, receivedAt: fixtureNow)
        let f = try await fixture(snapshot: snapshot, history: history)
        await forecaster.settle()
        let five = try #require(snapshot.fiveHour), weekly = try #require(snapshot.weekly)
        let fiveKey = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)
        let weeklyKey = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 10_080)
        let ready = LearnedForecast(state: .ready(projectedUsed: 61, low: 55, high: 70, runsOutAt: nil),
                                    observedAt: five.observedAt, targetAt: try #require(five.resetsAt), historyDays: 30)
        forecaster.results[fiveKey] = ready
        forecaster.results[weeklyKey] = LearnedForecast(state: .learning, observedAt: weekly.observedAt,
                                                        targetAt: try #require(weekly.resetsAt), historyDays: 3)
        let windows = f.service.limits().accounts[0].windows
        #expect(windows[0].learnedForecast == ready.info)
        #expect(windows[1].learnedForecast == nil, "a retained window in a fresh account shows nothing")
        usage.isEnabled = false
        #expect(f.service.limits().accounts[0].windows[0].learnedForecast == nil)
    }

    @Test("limits JSON is version 1, per account, and carries no identity fields")
    func limitsJSON() async throws {
        let f = try await fixture()
        let report = f.service.limits()
        #expect(report.version == 1 && report.vigilRunning)
        #expect(report.accounts.map(\.id) == ["codex", "codex2", "claude", "claude2"])
        #expect(report.accounts.map(\.status) == [.fresh, .fresh, .fresh, .disabled])
        let codex = try #require(report.accounts.first)
        #expect(codex.bankedResets == BankedResetLimits(count: 1))
        #expect(codex.windows.map(\.kind) == ["fiveHour", "weekly"])
        #expect(codex.windows.first?.usedPercent == 42 && codex.windows.first?.windowMinutes == 300)
        #expect(report.accounts[2].windows.map(\.kind) == ["fiveHour", "weekly", "model"])
        #expect(report.accounts[2].windows.last?.model == "fable")
        #expect(codex.t3Instances == nil, "missing settings.json omits the field")
        let json = String(decoding: try CLIJSON.encoder().encode(CLIResponse(limits: report)), as: UTF8.self)
        for secret in ["example.test", "SECRET", "email", "organization", "accountID", "credit", "Fable"] {
            #expect(!json.contains(secret), "leaked \(secret)")
        }
        #expect(json.contains("\"version\":1") && !json.contains("t3Instances"))
    }

    @Test("A failed refresh keeps the last good values, marked cached with the error")
    func failureKeepsLastGood() async throws {
        let f = try await fixture()
        f.fails.on = true
        f.clock.advance(16)
        #expect(f.service.refresh(account: "codex").started == ["codex"])
        try await waitUntil { !f.codex.row(for: .codex).isRefreshing }
        let codex = try #require(f.service.limits().accounts.first)
        #expect(codex.status == .cached)
        #expect(codex.error == "Probe timed out")
        #expect(codex.windows.count == 2)
        #expect(codex.lastSuccess == fixtureNow)
        #expect(codex.windows.allSatisfy { $0.pace?.position == .unknown })
    }

    @Test("refresh reports cooldown seconds and disabled accounts, then starts after 15 s")
    func refreshCooldown() async throws {
        let f = try await fixture()
        f.clock.advance(5)
        let skipped = f.service.refresh(account: nil)
        #expect(skipped.started.isEmpty)
        #expect(skipped.skipped.contains(.init(account: "codex", reason: "cooldown", secondsLeft: 10)))
        #expect(skipped.skipped.contains(.init(account: "claude", reason: "cooldown", secondsLeft: 10)))
        #expect(skipped.skipped.contains(.init(account: "claude2", reason: "disabled")))
        f.clock.advance(11)
        let started = f.service.refresh(account: "claude")
        #expect(started.started == ["claude"] && started.skipped.isEmpty)
        #expect(f.service.handle(CLIRequest(.refresh, account: "nope")).error == "Unknown account nope")
    }

    @Test("End to end: the CLI runner reads the service through a real socket")
    func endToEnd() async throws {
        let f = try await fixture()
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("vigil.sock")
        f.service.start(socketURL: url)
        defer { f.service.stop() }
        let result = await Task.detached {
            let client = CLISocketClient(socketURL: url)
            return CLIRunner(send: { try client.send($0) }, fallbackFolders: { [:] }, executablePath: "/x/vigil",
                             now: { fixtureNow.addingTimeInterval(60) }).run(["limits"])
        }.value
        #expect(result.code == CLIExit.ok)
        #expect(result.stdout.hasPrefix("codex · fresh · updated 0s ago\n  banked resets: 1\n  5h 42% used · below pace"))
        #expect(result.stdout.contains("resets in 2h 9m"))
        let refresh = await Task.detached {
            let client = CLISocketClient(socketURL: url)
            return CLIRunner(send: { try client.send($0) }, fallbackFolders: { [:] }, executablePath: "/x/vigil").run(["refresh", "--account", "codex"])
        }.value
        #expect(refresh.code == CLIExit.refused)
        #expect(refresh.stdout.contains("codex (cooldown, 15s left)"))
    }

    @Test("The cache reader understands what LastUsageCache writes")
    func cacheCompatibility() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("last-usage.json")
        let cache = LastUsageCache(fileURL: url)
        cache.save(LastUsageCache.Entry(Self.codexSnapshot()), for: "codex")
        var spent = Self.claudeReading()
        spent.fiveHour = .value(UsageWindow(durationMinutes: 300, usedPercent: 99, resetsAt: fixtureNow.addingTimeInterval(-1), observedAt: fixtureNow))
        var claudeRow = ClaudeUsageRow()
        claudeRow.apply(spent)
        cache.save(claudeRow.snapshot.flatMap(LastUsageCache.Entry.init), for: "claude2")
        let report = try #require(CachedLimits.report(cacheURL: url, now: fixtureNow.addingTimeInterval(600), t3Instances: ["claude2": ["claude2"]]))
        #expect(!report.vigilRunning)
        #expect(report.accounts.map(\.status) == [.cached, .unknown, .unknown, .cached])
        #expect(report.accounts[0].ageSeconds == 600 && report.accounts[0].windows.count == 2)
        // The spent 5-hour window is dropped, the weekly and model windows stay.
        #expect(report.accounts[3].windows.map(\.kind) == ["weekly", "model"])
        #expect(report.accounts[3].t3Instances == ["claude2"])
        let json = String(decoding: try CLIJSON.encoder().encode(report), as: UTF8.self)
        #expect(!json.contains("SECRET") && !json.contains("example.test") && !json.contains("2.1.300"))
    }
}

@Suite("CLI runner")
struct CLIRunnerTests {
    func runner(_ send: @escaping (CLIRequest) throws -> CLIResponse, cache: URL = URL(fileURLWithPath: "/nonexistent/c.json")) -> CLIRunner {
        CLIRunner(send: send, cacheURL: cache, t3SettingsURL: URL(fileURLWithPath: "/nonexistent/s.json"),
                  fallbackFolders: { [:] }, executablePath: "/Applications/Vigil.app/Contents/Helpers/vigil",
                  now: { fixtureNow }, sleep: { _ in })
    }

    static func notRunning(_ request: CLIRequest) throws -> CLIResponse { throw CLIClientError.notRunning }

    @Test("Vigil not running: limits falls back to the cache, marked cached, exit 0")
    func cachedFallback() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = dir.appendingPathComponent("last-usage.json")
        // The file as LastUsageCache writes it (default JSONEncoder dates).
        let observed = fixtureNow.addingTimeInterval(-300).timeIntervalSinceReferenceDate
        let reset = fixtureNow.addingTimeInterval(3_600).timeIntervalSinceReferenceDate
        try Data("""
        {"accounts":{"codex2":{"receivedAt":\(observed),"windows":[{"kind":"weekly","durationMinutes":10080,"usedPercent":55,"resetsAt":\(reset),"observedAt":\(observed)}]}},"version":1}
        """.utf8).write(to: cache)
        // The socket is genuinely absent: a real client on a missing path.
        let client = CLISocketClient(socketURL: dir.appendingPathComponent("vigil.sock"))
        let result = runner({ try client.send($0) }, cache: cache).run(["limits", "--json"])
        #expect(result.code == CLIExit.ok)
        let report = try CLIJSON.decoder.decode(LimitsReport.self, from: Data(result.stdout.utf8))
        #expect(!report.vigilRunning && report.version == 1)
        #expect(report.accounts.flatMap(\.windows).allSatisfy { $0.pace == nil })
        #expect(report.accounts[1].status == .cached && report.accounts[1].ageSeconds == 300)
        #expect(result.stdout.contains("\"vigilRunning\" : false"))
        let filtered = runner({ try client.send($0) }, cache: cache).run(["limits", "codex2"])
        #expect(filtered.code == CLIExit.ok && !filtered.stdout.contains("claude"))
        let text = runner({ try client.send($0) }, cache: cache).run(["limits"])
        #expect(text.stdout == """
        Vigil isn’t running · showing cached limits
        codex · unknown
        codex2 · cached · updated 5m ago
          weekly 55% used · resets in 1h
        claude · unknown
        claude2 · unknown

        """)
    }

    @Test("Limits filters select providers, aliases and unions without another probe")
    func filters() throws {
        let report = LimitsReport(vigilRunning: true, generatedAt: fixtureNow, accounts: [
            .init(id: "codex", status: .unknown),
            .init(id: "codex2", status: .fresh, windows: [WindowLimits(kind: "weekly", usedPercent: 55,
                windowMinutes: 10080, resetsAt: fixtureNow.addingTimeInterval(3600), observedAt: fixtureNow)],
                bankedResets: .init(count: 2)),
            .init(id: "claude", status: .failed, error: "Login required"),
            .init(id: "claude2", status: .disabled)
        ])
        let run = runner { request in
            #expect(request == CLIRequest(.limits))
            return CLIResponse(limits: report)
        }
        #expect(run.run(["limits", "codex2"]).stdout == "codex2 · fresh\n  banked resets: 2\n  weekly 55% used · resets in 1h\n")
        #expect(run.run(["limits", "claude"]).stdout == "claude · login required\nclaude2 · off\n")
        #expect(run.run(["limits", "codex1"]).stdout == "codex · no reading yet\n")
        for (names, ids) in [(["codex"], ["codex", "codex2"]), (["claude1"], ["claude"]),
                             (["codex2", "claude", "codex2"], ["codex2", "claude", "claude2"])] {
            let result = run.run(["limits", "--full", "--json"] + names)
            let decoded = try CLIJSON.decoder.decode(LimitsReport.self, from: Data(result.stdout.utf8))
            #expect(decoded.accounts.map(\.id) == ids)
        }
        let unknown = run.run(["limits", "nope"])
        #expect(unknown.code == 2)
        #expect(unknown.stderr == "vigil: Unknown name nope; valid names: codex, codex1, codex2, claude, claude1, claude2\n")
        let expiry = fixtureNow.addingTimeInterval(3600)
        let banked = AccountLimits(id: "codex2", status: .unknown, bankedResets: .init(count: 2, soonestExpiry: expiry))
        #expect(CLIText.limits(.init(vigilRunning: true, generatedAt: fixtureNow, accounts: [banked]), now: fixtureNow)
            .contains("banked resets: 2 (soonest expires \(CLIText.clock(expiry)))"))
        #expect(try CLIJSON.decoder.decode(AccountLimits.self, from: CLIJSON.encoder().encode(banked)) == banked)
    }

    @Test("Exit codes")
    func exitCodes() {
        #expect(runner(Self.notRunning).run([]).code == CLIExit.usage)
        #expect(runner(Self.notRunning).run(["bogus"]).code == CLIExit.usage)
        #expect(runner(Self.notRunning).run(["refresh", "--account", "nope"]).code == CLIExit.usage)
        #expect(runner(Self.notRunning).run(["limits"]).code == CLIExit.notRunning, "no cache")
        #expect(runner(Self.notRunning).run(["status"]).code == CLIExit.notRunning)
        #expect(runner(Self.notRunning).run(["refresh"]).code == CLIExit.notRunning)
        #expect(runner { _ in throw CLIClientError.refused }.run(["status"]).code == CLIExit.refused)
        let skipped = runner { _ in CLIResponse(refresh: RefreshReport(started: [], skipped: [.init(account: "codex", reason: "cooldown", secondsLeft: 9)])) }
        let result = skipped.run(["refresh"])
        #expect(result.code == CLIExit.refused && result.stdout == "Started: none\nSkipped: codex (cooldown, 9s left)\n")
        #expect(runner { _ in CLIResponse(refresh: RefreshReport(started: ["codex"], skipped: [])) }.run(["refresh"]).code == CLIExit.ok)
        let help = runner(Self.notRunning).run(["--help"])
        #expect(help.code == CLIExit.ok && help.stdout.contains("Path: /Applications/Vigil.app/Contents/Helpers/vigil"))
    }

    @Test("refresh --wait polls until the started accounts finish, then prints limits")
    func refreshWait() {
        final class Calls: @unchecked Sendable { var limits = 0 }
        let calls = Calls()
        let result = runner { request in
            switch request.command {
            case .refresh: return CLIResponse(refresh: RefreshReport(started: ["codex"], skipped: []))
            case .limits:
                calls.limits += 1
                let row = AccountLimits(id: "codex", status: .fresh, refreshing: calls.limits < 3, ageSeconds: 0)
                return CLIResponse(limits: LimitsReport(vigilRunning: true, generatedAt: fixtureNow, accounts: [row]))
            case .status, .sleep, .hold, .reset: return CLIResponse(error: "unexpected")
            }
        }.run(["refresh", "--wait"])
        #expect(calls.limits == 3)
        #expect(result.code == CLIExit.ok)
        #expect(result.stdout == "Started: codex\n\ncodex · fresh · updated 0s ago\n")
    }

    @Test("refresh --wait preserves a polling refusal or app error")
    func refreshWaitErrors() {
        for (response, code, message) in [
            (CLIResponse(refused: "permission denied"), CLIExit.refused, "refused: permission denied"),
            (CLIResponse(error: "Agent status unavailable"), CLIExit.usage, "Agent status unavailable"),
        ] {
            let result = runner { request in
                request.command == .refresh
                    ? CLIResponse(refresh: RefreshReport(started: ["codex"], skipped: [])) : response
            }.run(["refresh", "--wait"])
            #expect(result.code == code)
            #expect(result.stderr == "vigil: \(message)\n")
        }
        let result = runner { request in
            if request.command == .refresh {
                return CLIResponse(refresh: RefreshReport(started: ["codex"], skipped: []))
            }
            throw CLIClientError.failed("Vigil didn't answer in time")
        }.run(["refresh", "--wait"])
        #expect(result.code == CLIExit.notRunning)
        #expect(result.stderr == "vigil: Vigil didn't answer in time\n")
    }

    @Test("status text")
    func statusText() {
        let report = StatusReport(awake: true, reason: "Keeping Mac awake", agents: .init(working: 2, waiting: 1, unknown: 0), t3: .init(healthy: true))
        let result = runner { _ in CLIResponse(status: report) }.run(["status"])
        #expect(result.stdout == "Awake: yes · Keeping Mac awake\nAgents: 2 working · 1 waiting · 0 unknown\nT3: healthy\n")
    }

    @Test("Example limits output with T3 instances")
    func exampleOutput() {
        let window = { (kind: String, used: Double, minutes: Int, reset: TimeInterval) in
            WindowLimits(kind: kind, usedPercent: used, windowMinutes: minutes, resetsAt: fixtureNow.addingTimeInterval(reset), observedAt: fixtureNow.addingTimeInterval(-120))
        }
        var model = window("model", 30, 10_080, 90_000)
        model.model = "fable"
        let report = LimitsReport(vigilRunning: true, generatedAt: fixtureNow, accounts: [
            AccountLimits(id: "codex", status: .fresh, ageSeconds: 120, t3Instances: ["codex"],
                          windows: [window("fiveHour", 42, 300, 7_800), window("weekly", 17, 10_080, 200_000)]),
            AccountLimits(id: "codex2", status: .cached, ageSeconds: 4_000, error: "Probe timed out", t3Instances: ["codex2"],
                          windows: [window("weekly", 88, 10_080, 50_000)]),
            AccountLimits(id: "claude", status: .fresh, refreshing: true, ageSeconds: 120, t3Instances: ["claudeAgent"],
                          windows: [window("fiveHour", 8, 300, 3_600), window("weekly", 61, 10_080, 90_000), model]),
            AccountLimits(id: "claude2", status: .disabled, t3Instances: ["claude2"]),
        ])
        let text = CLIText.limits(report, now: fixtureNow)
        print(text)
        #expect(text.contains("claude2 (T3: claude2) · disabled"))
        #expect(text.contains("claude (T3: claudeAgent) · fresh · refreshing · updated 2m ago"))
        #expect(text.contains("  fable weekly 30% used · resets in 25h"))
    }
}

@Suite("T3 instance mapping")
struct T3InstanceTests {
    let home = URL(fileURLWithPath: "/Users/fixture")

    func write(_ json: String) throws -> (URL, URL) {
        let dir = try shortTempDir()
        let url = dir.appendingPathComponent("settings.json")
        try Data(json.utf8).write(to: url)
        return (dir, url)
    }

    @Test("Instances map by configured homePath; no homePath means the driver default")
    func mapping() throws {
        let (dir, url) = try write("""
        {"secretToken":"tok-SECRET-1","providerInstances":{
          "codex2":{"driver":"codex","displayName":"Example","enabled":true,"config":{"homePath":"~/.codex-secondary","apiKey":"sk-SECRET-2"}},
          "claude2":{"driver":"claudeAgent","config":{"homePath":"/Users/fixture/.claude-alt/"}},
          "codexWork":{"driver":"codex","config":{}},
          "grok":{"driver":"grok","config":{"homePath":"~/.codex"}},
          "broken":"not an object"
        }}
        """)
        defer { try? FileManager.default.removeItem(at: dir) }
        let folders = T3Instances.defaultFolders(userHome: home, codex2: home.appendingPathComponent(".codex-secondary"),
                                                 claude2: home.appendingPathComponent(".claude-alt"))
        let map = try #require(T3Instances.map(settingsURL: url, accountFolders: folders, userHome: home))
        #expect(map["codex"] == ["codex", "codexWork"])
        #expect(map["codex2"] == ["codex2"])
        #expect(map["claude"] == ["claudeAgent"])
        #expect(map["claude2"] == ["claude2"])
        // Only ids are emitted: nothing else from the file reaches the output.
        let report = LimitsReport(vigilRunning: true, generatedAt: fixtureNow, accounts: CLIAccounts.all.map {
            AccountLimits(id: $0, status: .unknown, t3Instances: map[$0])
        })
        let json = String(decoding: try CLIJSON.encoder().encode(report), as: UTF8.self)
        for leaked in ["SECRET", "Example", "homePath", ".codex-secondary", "grok", "broken"] { #expect(!json.contains(leaked), "leaked \(leaked)") }
        #expect(json.contains("\"t3Instances\":[\"claude2\"]"))
    }

    @Test("A listed built-in id overrides the default; a custom folder maps")
    func overrides() throws {
        let (dir, url) = try write("""
        {"providerInstances":{"claudeAgent":{"driver":"claudeAgent","config":{"homePath":"~/.claude-work"}}}}
        """)
        defer { try? FileManager.default.removeItem(at: dir) }
        let folders = T3Instances.defaultFolders(userHome: home, claude2: home.appendingPathComponent(".claude-work"))
        let map = try #require(T3Instances.map(settingsURL: url, accountFolders: folders, userHome: home))
        #expect(map["claude"] == [])
        #expect(map["claude2"] == ["claudeAgent"])
        #expect(map["codex"] == ["codex"])
    }

    @Test("Second accounts with no folder chosen are left out, never given a personal default")
    func noSecondFolders() {
        let folders = T3Instances.defaultFolders(userHome: home)
        #expect(Set(folders.keys) == ["codex", "claude"])
        #expect(folders["codex"]?.path == "/Users/fixture/.codex" && folders["claude"]?.path == "/Users/fixture/.claude")
    }

    @Test("A missing or unreadable file omits the mapping")
    func missing() throws {
        #expect(T3Instances.map(settingsURL: URL(fileURLWithPath: "/nonexistent/settings.json"), accountFolders: T3Instances.defaultFolders(userHome: home), userHome: home) == nil)
        let (dir, url) = try write("not json")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(T3Instances.map(settingsURL: url, accountFolders: T3Instances.defaultFolders(userHome: home), userHome: home) == nil)
    }
}

@Suite("Add to PATH link")
struct CLIPathLinkTests {
    @Test("Never overwrites a regular file; creates, keeps and replaces links")
    func link() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("Helpers/vigil")
        let link = dir.appendingPathComponent(".local/bin/vigil")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: link)
        guard case .refused = CLIPathLink.link(target: target, at: link) else { Issue.record("overwrote a file"); return }
        #expect(try String(contentsOf: link, encoding: .utf8) == "mine")

        try FileManager.default.removeItem(at: link)
        #expect(CLIPathLink.link(target: target, at: link) == .created)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(CLIPathLink.link(target: target, at: link) == .alreadyLinked)
        let other = dir.appendingPathComponent("Other/vigil")
        #expect(CLIPathLink.link(target: other, at: link) == .replacedLink)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == other.path)

        let folder = dir.appendingPathComponent("bin2/vigil")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard case .refused = CLIPathLink.link(target: target, at: folder) else { Issue.record("replaced a folder"); return }
    }
}

@Suite("CLI quota pace")
struct CLIQuotaPaceTests {
    @Test("Unknown, reached, around-reset and invalidated readings match PF1")
    func guardedReadings() {
        func window(_ used: Double, reset: Date? = fixtureNow.addingTimeInterval(9_000)) -> UsageWindow {
            UsageWindow(durationMinutes: 300, usedPercent: used, resetsAt: reset, observedAt: fixtureNow)
        }
        let around = CLIService.pace(window(50), fresh: true, now: fixtureNow)
        #expect(around.average.state == .aroundReset && around.average.runsOutAt == nil)
        let reached = CLIService.pace(window(100), fresh: true, now: fixtureNow)
        #expect(reached.average.state == .limitReached && reached.recent.state == .limitReached)
        let missing = CLIService.pace(window(80, reset: nil), fresh: true, now: fixtureNow)
        #expect(missing.position == .unknown && missing.average.state == .unavailable)
        let stale = CLIService.pace(window(80), fresh: false, now: fixtureNow)
        #expect(stale.position == .unknown && stale.recent.state == .unavailable)
        let invalid = CLIService.pace(window(80), fresh: true, now: fixtureNow,
                                     evidence: .init(invalidation: .usageDropped))
        #expect(invalid.average.state == .invalidated)
        #expect(invalid.average.reason == "Usage dropped without a reset")
    }

    @Test("Text labels both absolute run-out alternatives; refresh --wait carries pace")
    func textAndRefresh() throws {
        let w = UsageWindow(durationMinutes: 300, usedPercent: 80,
            resetsAt: fixtureNow.addingTimeInterval(9_000), observedAt: fixtureNow)
        let pace = CLIService.pace(w, fresh: true, now: fixtureNow, evidence: .init(recent: [
            .init(used: 60, at: fixtureNow.addingTimeInterval(-3_600)), .init(used: 80, at: fixtureNow)
        ]))
        let window = WindowLimits(kind: "fiveHour", usedPercent: 80, windowMinutes: 300,
            resetsAt: w.resetsAt, observedAt: fixtureNow, pace: pace)
        let report = LimitsReport(vigilRunning: true, generatedAt: fixtureNow,
            accounts: [.init(id: "codex", status: .fresh, windows: [window])])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE HH:mm"
        let expected = """
        codex · fresh
          5h 80% used · Above even pace · resets in 2h 30m
            window average: runs out ~\(formatter.string(from: fixtureNow.addingTimeInterval(2_250)))
            recent measured: runs out ~\(formatter.string(from: fixtureNow.addingTimeInterval(3_600)))

        """
        #expect(CLIText.limits(report, now: fixtureNow, full: true) == expected)
        let compact = """
        codex · fresh
          5h 80% used · above pace · runs out ~\(formatter.string(from: fixtureNow.addingTimeInterval(2_250))) · resets in 2h 30m

        """
        #expect(CLIText.limits(report, now: fixtureNow) == compact, "default: one line, the earlier run-out")
        let full = CLIRunnerTests().runner { _ in CLIResponse(limits: report) }.run(["limits", "--full"])
        #expect(full.code == CLIExit.ok && full.stdout == expected)
        let result = CLIRunnerTests().runner { request in
            request.command == .refresh
                ? CLIResponse(refresh: .init(started: ["codex"], skipped: []))
                : CLIResponse(limits: report)
        }.run(["refresh", "--wait"])
        #expect(result.code == CLIExit.ok && result.stdout == "Started: codex\n\n" + compact)
        let json = CLIRunnerTests().runner { _ in CLIResponse(limits: report) }.run(["limits", "--json"])
        #expect(try CLIJSON.decoder.decode(LimitsReport.self, from: Data(json.stdout.utf8)) == report)
        print("PACE EXAMPLE:\n" + compact + expected)
        print("PACE JSON: " + String(decoding: try CLIJSON.encoder().encode(pace), as: UTF8.self))
    }

    @Test("Every projection state maps without inventing dates")
    func projectionStates() {
        let cases: [(QuotaPace.Projection, WindowPace.Projection.State)] = [
            (.aroundReset, .aroundReset), (.lasts(remaining: 23), .lasts), (.limitReached, .limitReached),
            (.resetDue, .resetDue), (.unavailable, .unavailable), (.tooEarly, .tooEarly),
            (.collecting, .collecting), (.tooLittle, .tooLittle),
            (.invalidated(.usageDropped), .invalidated), (.invalidated(.resetChanged), .invalidated)
        ]
        for (source, state) in cases {
            let mapped = CLIService.projection(source, label: "window average", resetsAt: fixtureNow)
            #expect(mapped.state == state && mapped.runsOutAt == nil)
            if case .lasts(let remaining) = source { #expect(mapped.remainingPercent == remaining) }
            if case .invalidated(let reason) = source { #expect(mapped.reason == reason.text) }
        }
    }

    @Test("Old JSON decodes and optional pace round-trips additively")
    func compatibility() throws {
        let json = """
        {"kind":"weekly","usedPercent":64,"windowMinutes":10080,"resetsAt":"2027-01-17T08:00:00Z","observedAt":"2027-01-15T08:00:00Z"}
        """
        var window = try CLIJSON.decoder.decode(WindowLimits.self, from: Data(json.utf8))
        #expect(window.pace == nil)
        window.pace = WindowPace(position: .above, elapsedPercent: 50,
            average: .init(label: "window average", state: .aroundReset),
            recent: .init(label: "recent measured", state: .collecting))
        let data = try CLIJSON.encoder().encode(window)
        #expect(try CLIJSON.decoder.decode(WindowLimits.self, from: data) == window)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["kind", "usedPercent", "windowMinutes", "resetsAt", "observedAt", "pace"])
    }

    @Test("Pace preserves inclusive boundaries and absolute projection dates")
    func positionsAndDates() throws {
        for (used, position) in [(47.9, "below"), (48, "on"), (52, "on"), (52.1, "above")] {
            let w = UsageWindow(durationMinutes: 300, usedPercent: used,
                                resetsAt: fixtureNow.addingTimeInterval(9_000), observedAt: fixtureNow)
            let pace = CLIService.pace(w, fresh: true, now: fixtureNow)
            #expect(pace.position.rawValue == position)
            #expect(pace.elapsedPercent == 50)
        }
        let w = UsageWindow(durationMinutes: 300, usedPercent: 80,
                            resetsAt: fixtureNow.addingTimeInterval(9_000), observedAt: fixtureNow)
        let pace = CLIService.pace(w, fresh: true, now: fixtureNow, evidence: .init(recent: [
            .init(used: 60, at: fixtureNow.addingTimeInterval(-3_600)), .init(used: 80, at: fixtureNow)
        ]))
        #expect(pace.average.state == .runsOut)
        #expect(pace.average.runsOutAt == fixtureNow.addingTimeInterval(2_250))
        #expect(pace.recent.runsOutAt == fixtureNow.addingTimeInterval(3_600))
        #expect(pace.average.label == "window average" && pace.recent.label == "recent measured")
    }
}
