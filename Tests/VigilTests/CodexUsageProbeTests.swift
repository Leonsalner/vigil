import Darwin
import Foundation
import Testing
@testable import Vigil

@Suite("Codex usage probe", .serialized)
struct CodexUsageProbeTests {
    @Test("Protocol is ID-correlated, notifications are ignored, and server requests are rejected")
    func protocolSequence() async throws {
        let fixture = try Fixture(script: #"""
        #!/bin/sh
        IFS= read -r line; printf '%s\n' "$line" >> "$VIGIL_REQUESTS"
        printf '%s\n' '{"method":"remoteControl/status/changed","params":{}}'
        printf '{"id":1,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
        IFS= read -r line; printf '%s\n' "$line" >> "$VIGIL_REQUESTS"
        IFS= read -r line; printf '%s\n' "$line" >> "$VIGIL_REQUESTS"
        printf '%s\n' '{"id":2,"result":{"account":{"type":"chatgpt","email":"a@example.test","planType":"plus"},"requiresOpenaiAuth":true}}'
        IFS= read -r line; printf '%s\n' "$line" >> "$VIGIL_REQUESTS"
        printf '%s\n' '{"id":99,"method":"unknown/server/request","params":{}}'
        IFS= read -r line; printf '%s\n' "$line" >> "$VIGIL_REQUESTS"
        printf '%s\n' '{"id":3,"result":{"accountId":"acct-a","rateLimitResetCredits":{"availableCount":3,"credits":[{"status":"available","expiresAt":1900000000}]},"rateLimits":{"limitId":"codex","primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1900000000},"secondary":{"usedPercent":34,"windowDurationMins":10080,"resetsAt":1900600000}}}}'
        """#)
        defer { fixture.remove() }
        let probe = fixture.probe()
        let result = try await probe.read(account: .codex)
        #expect(result.fiveHour?.usedPercent == 12)
        #expect(result.weekly?.usedPercent == 34)
        #expect(result.email == "a@example.test")
        #expect(result.accountID == "acct-a")
        #expect(result.bankedResets == BankedResets(count: 3, available: [BankedReset(expiry: Date(timeIntervalSince1970: 1_900_000_000))]))
        let requests = try String(contentsOf: fixture.root.appendingPathComponent("requests"), encoding: .utf8)
        #expect(requests.contains(#""method":"account\/read"#))
        #expect(requests.contains(#""refreshToken":false"#))
        #expect(requests.contains(#""method":"account\/rateLimits\/read"#))
        #expect(requests.contains(#""excludeResetCreditDetails":false"#))
        let methods = requests.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["method"] as? String
        }
        #expect(methods.filter { $0 == "account/rateLimits/read" }.count == 1)
        #expect(!requests.contains("supportsLunaReserve"))
        #expect(requests.contains(#""code":-32601"#))
    }

    @Test("Null account is login-required and child is reaped")
    func loginRequiredAndReaped() async throws {
        let fixture = try Fixture(script: #"""
        #!/bin/sh
        IFS= read -r line
        printf '{"id":1,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
        IFS= read -r line
        IFS= read -r line
        printf '%s\n' '{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}'
        """#)
        defer { fixture.remove() }
        do {
            _ = try await fixture.probe().read(account: .codex)
            Issue.record("Expected login-required failure")
        } catch let error as CodexUsageError {
            #expect(error == .loginRequired)
        }
    }

    @Test("Dead stdin does not deliver SIGPIPE to the host")
    func noSIGPIPE() async throws {
        let fixture = try Fixture(script: "#!/bin/sh\nexit 0\n")
        defer { fixture.remove() }
        do {
            _ = try await fixture.probe().read(account: .codex)
            Issue.record("Expected child exit")
        } catch let error as CodexUsageError {
            #expect(error == .childExited || error == .protocolFailure)
        }
    }

    @Test("Cancellation before spawn does not launch a child")
    func cancellationBeforeSpawn() async throws {
        let fixture = try Fixture(
            script: "#!/bin/sh\nprintf launched > \"$VIGIL_MARKER\"\n",
            extraEnvironmentMarker: true
        )
        defer { fixture.remove() }
        let reachedSpawn = DispatchSemaphore(value: 0)
        let allowSpawn = DispatchSemaphore(value: 0)
        let probe = fixture.probe(beforeSpawn: {
            reachedSpawn.signal()
            allowSpawn.wait()
        })
        let task = Task { try await probe.read(account: .codex) }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                reachedSpawn.wait()
                continuation.resume()
            }
        }
        task.cancel()
        allowSpawn.signal()
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch let error as CodexUsageError {
            #expect(error == .cancelled)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.marker.path))
    }

    @Test("Spawn failure removes the private temporary directory")
    func spawnFailureCleanup() async throws {
        let fixture = try Fixture(script: "not an executable image\n")
        defer { fixture.remove() }
        do {
            _ = try await fixture.probe().read(account: .codex)
            Issue.record("Expected spawn failure")
        } catch let error as CodexUsageError {
            #expect(error == .childExited)
        }
        let temporaryRoot = fixture.root.appendingPathComponent("tmp")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: temporaryRoot.path)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test("Busy lock is per home while distinct homes remain independent")
    func lockAndIndependentHomes() async throws {
        let fixture = try Fixture(script: #"""
        #!/bin/sh
        IFS= read -r line
        sleep 0.3
        printf '{"id":1,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
        IFS= read -r line; IFS= read -r line
        printf '%s\n' '{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}'
        """#)
        defer { fixture.remove() }
        let first = fixture.probe()
        let firstTask = Task { try await first.read(account: .codex) }
        try await Task.sleep(for: .milliseconds(80))
        do {
            _ = try await fixture.probe().read(account: .codex)
            Issue.record("Expected busy lock")
        } catch let error as CodexUsageError {
            #expect(error == .busy)
        }
        do {
            _ = try await fixture.probe().read(account: .codex2)
        } catch let error as CodexUsageError {
            #expect(error == .loginRequired)
        }
        _ = try? await firstTask.value
    }

    @Test("TERM reaches a default child and KILL cleans a TERM-ignoring descendant group")
    func terminationAndDescendants() async throws {
        let defaultFixture = try Fixture(script: #"""
        #!/bin/sh
        IFS= read -r line
        while :; do sleep 1; done
        """#)
        defer { defaultFixture.remove() }
        let probe = defaultFixture.probe(deadline: 2, exitGrace: 0.05, termGrace: 0.2)
        let task = Task { try await probe.read(account: .codex) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        _ = try? await task.value

        let stubbornFixture = try Fixture(script: #"""
        #!/bin/sh
        trap '' TERM
        (trap '' TERM; while :; do sleep 1; done) &
        printf '%s' "$!" > "$VIGIL_DESCENDANT"
        IFS= read -r line
        while :; do sleep 1; done
        """#, extraEnvironmentMarker: true)
        defer { stubbornFixture.remove() }
        let stubborn = stubbornFixture.probe(deadline: 2, exitGrace: 0.05, termGrace: 0.1)
        let stubbornTask = Task { try await stubborn.read(account: .codex) }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: stubbornFixture.descendant.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: stubbornFixture.descendant.path))
        stubbornTask.cancel()
        _ = try? await stubbornTask.value
        let pidText = try String(contentsOf: stubbornFixture.descendant, encoding: .utf8)
        let descendantPID = pid_t(pidText)!
        for _ in 0..<20 where kill(descendantPID, 0) == 0 { usleep(10_000) }
        #expect(kill(descendantPID, 0) == -1 && errno == ESRCH)
    }

    @Test("Successful leader exit still cleans its inherited descendant group")
    func successfulExitCleansDescendants() async throws {
        let fixture = try Fixture(script: #"""
        #!/bin/sh
        (trap '' TERM HUP; while :; do sleep 1; done) </dev/null >/dev/null 2>&1 &
        printf '%s' "$!" > "$VIGIL_DESCENDANT"
        IFS= read -r line
        printf '{"id":1,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
        IFS= read -r line; IFS= read -r line
        printf '%s\n' '{"id":2,"result":{"account":{"type":"chatgpt","email":"a@example.test","planType":"plus"},"requiresOpenaiAuth":true}}'
        IFS= read -r line
        printf '%s\n' '{"id":3,"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":12,"windowDurationMins":300}}}}'
        exit 0
        """#, extraEnvironmentMarker: true)
        defer { fixture.remove() }
        _ = try await fixture.probe(exitGrace: 0.05, termGrace: 0.05).read(account: .codex)
        let pidText = try String(contentsOf: fixture.descendant, encoding: .utf8)
        let descendantPID = try #require(pid_t(pidText))
        defer { if kill(descendantPID, 0) == 0 { kill(descendantPID, SIGKILL) } }
        for _ in 0..<20 where kill(descendantPID, 0) == 0 { usleep(10_000) }
        #expect(kill(descendantPID, 0) == -1 && errno == ESRCH)
    }

    @Test("Codex 2 with no folder chosen never spawns and never falls back to ~/.codex")
    func noChosenHomeNoSpawn() async throws {
        let fixture = try Fixture(
            script: "#!/bin/sh\nprintf launched > \"$VIGIL_MARKER\"\n",
            extraEnvironmentMarker: true
        )
        fixture.codex2HomeChosen = false
        defer { fixture.remove() }
        let spawnAttempts = SpawnCounter()
        do {
            _ = try await fixture.probe(beforeSpawn: { spawnAttempts.increment() }).read(account: .codex2)
            Issue.record("Expected a missing-home failure")
        } catch let error as CodexUsageError {
            #expect(error == .accountHomeMissing)
        }
        #expect(spawnAttempts.value == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.marker.path))
        #expect(CodexAccountID.codex2.homeURL(userHome: fixture.root) == nil)
    }

    @Test("A missing account home fails before lock or spawn and never recreates the home")
    func missingHomeNoSpawn() async throws {
        let fixture = try Fixture(
            script: "#!/bin/sh\nprintf launched > \"$VIGIL_MARKER\"\n",
            extraEnvironmentMarker: true
        )
        defer { fixture.remove() }
        let home = fixture.root.appendingPathComponent("home/.codex-work")
        try FileManager.default.removeItem(at: home)
        let spawnAttempts = SpawnCounter()
        do {
            _ = try await fixture.probe(beforeSpawn: { spawnAttempts.increment() }).read(account: .codex2)
            Issue.record("Expected a missing-home failure")
        } catch let error as CodexUsageError {
            #expect(error == .accountHomeMissing)
            #expect(error.displayMessage == "Account folder not found")
        }
        #expect(spawnAttempts.value == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.marker.path))
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    @Test("A home removed after a prior success is not spawned into, and the store keeps its values")
    @MainActor
    func homeRemovedAfterSuccess() async throws {
        let fixture = try Fixture(script: #"""
        #!/bin/sh
        IFS= read -r line
        printf '{"id":1,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
        IFS= read -r line
        IFS= read -r line
        printf '%s\n' '{"id":2,"result":{"account":{"type":"chatgpt","email":"a@example.test"}}}'
        IFS= read -r line
        printf '%s\n' '{"id":3,"result":{"accountId":"acct-a","rateLimits":{"limitId":"codex","primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1900000000}}}}'
        """#)
        defer { fixture.remove() }
        let spawnAttempts = SpawnCounter()
        let probe = fixture.probe(beforeSpawn: { spawnAttempts.increment() })
        let homeRoot = fixture.root.appendingPathComponent("home")
        let clock = ManualClock()
        let store = CodexUsageStore(
            clock: clock.now, wallClock: Date.init,
            probe: { account in
                guard account == .codex else { throw CodexUsageError.accountHomeMissing }
                return try await probe.read(account: account)
            },
            homeCheck: { UsageSetupCheck.codexHomeExists($0, userHome: homeRoot) }
        )
        store.start(scheduleTimer: false)
        for _ in 0..<200 where store.row(for: .codex).isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.row(for: .codex).snapshot?.fiveHour?.usedPercent == 12)
        #expect(spawnAttempts.value == 1)

        try FileManager.default.removeItem(at: homeRoot.appendingPathComponent(".codex"))
        clock.advance(15)
        #expect(store.refresh(account: .codex))
        for _ in 0..<200 where store.row(for: .codex).isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        let row = store.row(for: .codex)
        #expect(row.failure == .accountHomeMissing)
        #expect(row.snapshot?.fiveHour?.usedPercent == 12)
        #expect(store.availability(.codex) == .present)
        #expect(spawnAttempts.value == 1)
        #expect(!FileManager.default.fileExists(atPath: homeRoot.appendingPathComponent(".codex").path))
        store.stop()
    }

    @Test(
        "Resolved native binary starts in an empty home when opt-in is set",
        .enabled(if: ProcessInfo.processInfo.environment["VIGIL_NATIVE_SMOKE"] == "1")
    )
    func nativeSmoke() async throws {
        let fixture = try Fixture(script: nil)
        defer { fixture.remove() }
        do {
            _ = try await fixture.nativeProbe().read(account: .codex)
            Issue.record("An empty home must not be authenticated")
        } catch let error as CodexUsageError {
            #expect(error == .loginRequired || error == .protocolFailure)
        }
    }
}

/// B45: the confirmed reset operation against fake app-servers. No real Codex is launched.
extension CodexUsageProbeTests {
    static let preflight = #"{"id":3,"result":{"accountId":"acct-a","rateLimitResetCredits":{"availableCount":2,"credits":[{"id":"cr-late","status":"available","expiresAt":1900600000},{"id":"cr-soon","status":"available","expiresAt":1900000000}]},"rateLimits":{"limitId":"codex","primary":{"usedPercent":0,"windowDurationMins":300,"resetsAt":1900000000}}}}"#
    static let final = #"{"id":5,"result":{"accountId":"acct-a","rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"cr-late","status":"available","expiresAt":1900600000}]},"rateLimits":{"limitId":"codex","primary":{"usedPercent":0,"windowDurationMins":300,"resetsAt":1900018000}}}}"#

    /// Handshake, preflight reply, then `consume` and `final` shell lines; every request is logged.
    static func useScript(preflight: String = preflight, consume: String, final: String = "printf '%s\\n' '\(final)'", delay: String = "") -> String {
        """
        #!/bin/sh
        log() { printf '%s\\n' "$1" >> "$VIGIL_REQUESTS"; }
        IFS= read -r line; log "$line"
        printf '{"id":1,"result":{"codexHome":"%s"}}\\n' "$CODEX_HOME"
        IFS= read -r line; log "$line"
        IFS= read -r line; log "$line"
        printf '%s\\n' '{"id":2,"result":{"account":{"type":"chatgpt","email":"a@example.test"}}}'
        IFS= read -r line; log "$line"
        \(delay)
        printf '%s\\n' '\(preflight)'
        IFS= read -r line || exit 0; log "$line"
        \(delay)
        \(consume)
        IFS= read -r line || exit 0; log "$line"
        \(delay)
        \(final)
        IFS= read -r line
        """
    }

    static func reply(_ json: String) -> String { "printf '%s\\n' '\(json)'" }

    func request(creditID: String? = "cr-soon", identity: String = "id:acct-a") -> CodexResetRequest {
        CodexResetRequest(account: .codex, expectedIdentity: identity, creditID: creditID, expiry: nil)
    }

    fileprivate func requests(_ fixture: Fixture) -> [[String: Any]] {
        let text = (try? String(contentsOf: fixture.root.appendingPathComponent("requests"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    fileprivate func methods(_ fixture: Fixture) -> [String] { requests(fixture).compactMap { $0["method"] as? String } }

    @Test("Use: same read-only handshake, detailed preflight, one consume with UUID and creditId, one final read")
    func useResetSequence() async throws {
        let fixture = try Fixture(script: Self.useScript(consume: Self.reply(#"{"id":4,"result":{"outcome":"reset"}}"#)))
        defer { fixture.remove() }
        let report = await fixture.probe().useReset(request())
        #expect(report.outcome == .reset && report.refreshFailure == nil)
        #expect(report.reading?.bankedResets?.count == 1 && report.reading?.fiveHour?.resetsAt == Date(timeIntervalSince1970: 1_900_018_000))
        #expect(methods(fixture) == ["initialize", "initialized", "account/read", "account/rateLimits/read",
                                     "account/rateLimitResetCredit/consume", "account/rateLimits/read"])
        let all = requests(fixture)
        #expect((all[2]["params"] as? [String: Any])?["refreshToken"] as? Bool == false)
        #expect(all.filter { $0["method"] as? String == "account/rateLimits/read" }
            .allSatisfy { ($0["params"] as? [String: Any])?["excludeResetCreditDetails"] as? Bool == false })
        let params = try #require(all[4]["params"] as? [String: Any])
        #expect(Set(params.keys) == ["idempotencyKey", "creditId"] && params["creditId"] as? String == "cr-soon")
        #expect(UUID(uuidString: try #require(params["idempotencyKey"] as? String)) != nil)
        #expect(!report.statusText.contains("cr-"))
    }

    @Test("Use: provider-chosen credit omits creditId; every reported outcome maps and still refreshes once")
    func useResetOutcomes() async throws {
        for (raw, outcome) in [("reset", CodexResetOutcome.reset), ("alreadyRedeemed", .alreadyRedeemed),
                               ("nothingToReset", .nothingToReset), ("noCredit", .noCredit), ("surprise", .unknown)] {
            let fixture = try Fixture(script: Self.useScript(consume: Self.reply(#"{"id":4,"result":{"outcome":"\#(raw)"}}"#)))
            defer { fixture.remove() }
            let report = await fixture.probe().useReset(request(creditID: nil))
            #expect(report.outcome == outcome && report.reading != nil)
            let consume = requests(fixture).filter { $0["method"] as? String == "account/rateLimitResetCredit/consume" }
            #expect(consume.count == 1 && (consume.first?["params"] as? [String: Any]).map { Set($0.keys) } == ["idempotencyKey"])
            #expect(methods(fixture).filter { $0 == "account/rateLimits/read" }.count == 2)
        }
    }

    @Test("Use: -32601 is unsupported; any other error reply is unknown; neither is retried")
    func useResetErrors() async throws {
        for (code, outcome) in [(-32601, CodexResetOutcome.unsupported), (-32000, .unknown)] {
            let fixture = try Fixture(script: Self.useScript(consume: Self.reply(#"{"id":4,"error":{"code":\#(code),"message":"server says SECRET"}}"#)))
            defer { fixture.remove() }
            let report = await fixture.probe().useReset(request())
            #expect(report.outcome == outcome && !report.statusText.contains("SECRET"))
            #expect(methods(fixture).filter { $0 == "account/rateLimitResetCredit/consume" }.count == 1)
        }
    }

    @Test("Use: changed identity, missing selected credit or zero count stops before consume with the fresh reading")
    func useResetPreflightAbort() async throws {
        let zero = #"{"id":3,"result":{"accountId":"acct-a","rateLimitResetCredits":{"availableCount":0},"rateLimits":{"limitId":"codex","primary":{"usedPercent":0,"windowDurationMins":300}}}}"#
        for (preflight, request) in [(Self.preflight, request(identity: "id:acct-b")),
                                     (Self.preflight, request(creditID: "cr-gone")),
                                     (zero, request(creditID: nil))] {
            let fixture = try Fixture(script: Self.useScript(preflight: preflight, consume: Self.reply(#"{"id":4,"result":{"outcome":"reset"}}"#)))
            defer { fixture.remove() }
            let report = await fixture.probe().useReset(request)
            #expect(report.outcome == .targetChanged && report.reading != nil)
            #expect(!methods(fixture).contains("account/rateLimitResetCredit/consume"))
        }
    }

    @Test("Use: failures before dispatch are not sent; lost reply, exit or timeout after dispatch are unknown")
    func useResetUncertainty() async throws {
        let login = try Fixture(script: #"""
        #!/bin/sh
        IFS= read -r line
        printf '{"id":1,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
        IFS= read -r line; IFS= read -r line
        printf '%s\n' '{"id":2,"result":{"account":null}}'
        """#)
        defer { login.remove() }
        #expect(await login.probe().useReset(request()).outcome == .notSent(.loginRequired))
        try FileManager.default.removeItem(at: login.root.appendingPathComponent("home/.codex"))
        #expect(await login.probe().useReset(request()).outcome == .notSent(.accountHomeMissing))

        // Only `sleep 3` is a timeout proof; the others fail at once and get the default deadline.
        for (consume, deadline) in [("exit 0", 5.0), ("sleep 3", 1.0), (#"printf '%s\n' 'not json'"#, 5.0)] {
            let fixture = try Fixture(script: Self.useScript(consume: consume))
            defer { fixture.remove() }
            let report = await fixture.probe(deadline: deadline).useReset(request())
            #expect(report.outcome == .unknown && report.reading == nil)
            #expect(methods(fixture).filter { $0 == "account/rateLimitResetCredit/consume" }.count == 1)
            #expect(methods(fixture).filter { $0 == "account/rateLimits/read" }.count == 1)
        }
    }

    @Test("Use: a failed final read keeps the outcome and reports the refresh failure")
    func useResetFinalReadFailure() async throws {
        let fixture = try Fixture(script: Self.useScript(consume: Self.reply(#"{"id":4,"result":{"outcome":"reset"}}"#),
                                                         final: Self.reply(#"{"id":5,"error":{"code":-1,"message":"x"}}"#)))
        defer { fixture.remove() }
        let report = await fixture.probe().useReset(request())
        #expect(report.outcome == .reset && report.reading == nil && report.refreshFailure == .protocolFailure)
        #expect(report.statusText == "Reset applied; couldn’t refresh limits" && report.isError)
    }

    @Test("Use: the deadline restarts for each of the three steps")
    func useResetPerStepDeadline() async throws {
        let fixture = try Fixture(script: Self.useScript(consume: Self.reply(#"{"id":4,"result":{"outcome":"reset"}}"#), delay: "sleep 1.2"))
        defer { fixture.remove() }
        let started = Date()
        let report = await fixture.probe(deadline: 3).useReset(request())
        // Three 1.2 s steps exceed one 3 s deadline, so success shows each step restarted it. The first
        // step's budget also covers spawn and handshake, so it needs room on a loaded machine.
        #expect(report.outcome == .reset && report.reading != nil && Date().timeIntervalSince(started) > 3.6)
    }
}

private final class SpawnCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock().now
    func now() -> ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ seconds: Int) { lock.withLock { instant += .seconds(seconds) } }
}

private final class Fixture: @unchecked Sendable {
    let root: URL
    let executable: URL?
    let marker: URL
    let descendant: URL

    init(script: String?, extraEnvironmentMarker: Bool = false) throws {
        var template = Array("/private/tmp/vigil-probe-tests-XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw CodexUsageError.protocolFailure }
        let end = template.firstIndex(of: 0) ?? template.endIndex
        root = URL(fileURLWithPath: String(decoding: template[..<end].map(UInt8.init(bitPattern:)), as: UTF8.self), isDirectory: true)
        marker = root.appendingPathComponent("term-marker")
        descendant = root.appendingPathComponent("descendant-pid")
        if var script {
            script = script.replacingOccurrences(of: "$VIGIL_REQUESTS", with: root.appendingPathComponent("requests").path)
            if extraEnvironmentMarker {
                script = script.replacingOccurrences(of: "$VIGIL_MARKER", with: marker.path)
                script = script.replacingOccurrences(of: "$VIGIL_DESCENDANT", with: descendant.path)
            }
            let url = root.appendingPathComponent("fake-codex")
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            executable = url
        } else {
            executable = nil
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("home/.codex"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("home/.codex-work"), withIntermediateDirectories: true)
    }

    /// The default per-step deadline only bounds a failing run: stubs reply at once, but a
    /// loaded parallel `swift test` can delay a shell stub past 1 s. Timeout proofs pass
    /// their own short deadline.
    func probe(
        deadline: TimeInterval = 5,
        exitGrace: TimeInterval = 0.05,
        termGrace: TimeInterval = 0.1,
        beforeSpawn: (@Sendable () -> Void)? = nil
    ) -> CodexUsageProbe {
        CodexUsageProbe(configuration: configuration(
            executableURL: executable,
            deadline: deadline,
            exitGrace: exitGrace,
            termGrace: termGrace,
            beforeSpawn: beforeSpawn
        ))
    }

    func nativeProbe() throws -> CodexUsageProbe {
        let resolved = try CodexExecutableResolver.resolve(configuration: CodexProbeConfiguration())
        return CodexUsageProbe(configuration: configuration(
            executableURL: resolved.executableURL,
            deadline: 20,
            exitGrace: 1,
            termGrace: 1,
            beforeSpawn: nil
        ))
    }

    private func configuration(
        executableURL: URL?,
        deadline: TimeInterval,
        exitGrace: TimeInterval,
        termGrace: TimeInterval,
        beforeSpawn: (@Sendable () -> Void)?
    ) -> CodexProbeConfiguration {
        var configuration = CodexProbeConfiguration(
            executableURL: executableURL,
            userHome: root.appendingPathComponent("home"),
            lockDirectory: root.appendingPathComponent("locks"),
            temporaryRoot: root.appendingPathComponent("tmp"),
            deadline: deadline,
            exitGrace: exitGrace,
            termGrace: termGrace,
            beforeSpawn: beforeSpawn
        )
        configuration.codex2Home = CodexHomeFolder(codex2Home)
        return configuration
    }

    /// Codex 2's chosen folder; nil is none chosen.
    var codex2Home: URL? { codex2HomeChosen ? root.appendingPathComponent("home/.codex-work", isDirectory: true) : nil }
    var codex2HomeChosen = true

    func remove() { try? FileManager.default.removeItem(at: root) }
}
