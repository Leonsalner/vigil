import Darwin
import Foundation
import Testing
@testable import Vigil

/// Fake children only: no test in this suite launches the real `claude` binary.
@Suite("Claude usage probe", .serialized)
struct ClaudeUsageProbeTests {
    // MARK: Resolver

    @Test("Resolver follows ~/.local/bin symlink into versions and records the version")
    func resolverSymlink() throws {
        let fixture = try ClaudeFixture(script: nil)
        defer { fixture.remove() }
        let binary = try fixture.installMachO(version: "2.1.278")
        try fixture.link(".local/bin/claude", to: binary)
        let resolved = try ClaudeExecutableResolver.resolve(configuration: fixture.configuration(injected: false))
        #expect(resolved.executableURL == binary.resolvingSymlinksInPath())
        #expect(resolved.version == "2.1.278")
    }

    @Test("Resolver falls back to the highest semantic version directory")
    func resolverHighestVersion() throws {
        let fixture = try ClaudeFixture(script: nil)
        defer { fixture.remove() }
        _ = try fixture.installMachO(version: "2.1.273")
        _ = try fixture.installMachO(version: "2.1.1000")
        _ = try fixture.installMachO(version: "2.1.276")
        let resolved = try ClaudeExecutableResolver.resolve(configuration: fixture.configuration(injected: false))
        #expect(resolved.version == "2.1.1000")
    }

    @Test("Resolver rejects script launchers, too-old versions, fnm multishells and missing installs")
    func resolverRejections() throws {
        let script = try ClaudeFixture(script: nil)
        defer { script.remove() }
        try script.writeExecutable(".local/bin/claude", "#!/bin/sh\nexec node cli.js \"$@\"\n")
        #expect(throws: ClaudeUsageError.executableUnsupported) {
            try ClaudeExecutableResolver.resolve(configuration: script.configuration(injected: false))
        }

        let old = try ClaudeFixture(script: nil)
        defer { old.remove() }
        _ = try old.installMachO(version: "2.1.190")
        #expect(throws: ClaudeUsageError.claudeTooOld) {
            try ClaudeExecutableResolver.resolve(configuration: old.configuration(injected: false))
        }

        let multishell = try ClaudeFixture(script: nil)
        defer { multishell.remove() }
        let shim = try multishell.writeExecutable("fnm_multishells/1/bin/claude", "#!/bin/sh\n")
        var configuration = multishell.configuration(injected: false)
        configuration.executableURL = shim
        #expect(throws: ClaudeUsageError.executableUnavailable) { try ClaudeExecutableResolver.resolve(configuration: configuration) }

        let missing = try ClaudeFixture(script: nil)
        defer { missing.remove() }
        #expect(throws: ClaudeUsageError.executableUnavailable) {
            try ClaudeExecutableResolver.resolve(configuration: missing.configuration(injected: false))
        }
    }

    // MARK: Spawn contract and protocol

    @Test("Exact argv and env, request order, interleaved frames, fragments and denied CLI requests")
    func protocolSequence() async throws {
        let fixture = try ClaudeFixture(script: #"""
        #!/bin/sh
        printf '%s\n' "$@" > "$VIGIL_ROOT/argv"
        env > "$VIGIL_ROOT/env"
        pwd > "$VIGIL_ROOT/cwd"
        IFS= read -r line; printf '%s\n' "$line" >> "$VIGIL_ROOT/requests"
        printf '%s\n' '{"type":"system","subtype":"init","session_id":"s"}'
        printf '%s\n' '{"type":"keep_alive"}'
        printf '%s\n' '{"type":"control_request","request_id":"cli-7","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{}}}'
        IFS= read -r line; printf '%s\n' "$line" >> "$VIGIL_ROOT/requests"
        printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"other","response":{}}}'
        printf '%s' '{"type":"control_response","response":{"subtype":"success","request_id":"vigil-1",'
        sleep 0.1
        printf '%s\n' '"response":{"account":{"email":"a@example.test","subscriptionType":"max","tokenSource":"claude.ai","apiProvider":"firstParty"},"commands":[]}}}'
        IFS= read -r line; printf '%s\n' "$line" >> "$VIGIL_ROOT/requests"
        printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"vigil-2","response":{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":12,"resets_at":"2027-01-15T08:00:00Z"},"seven_day":{"utilization":34,"resets_at":null},"model_scoped":[{"display_name":"Fable","utilization":56,"resets_at":null}]}}}}'
        IFS= read -r line || exit 0
        """#)
        defer { fixture.remove() }
        let reading = try await fixture.probe().read()
        #expect(reading.fiveHour.window?.usedPercent == 12)
        #expect(reading.weekly.window?.usedPercent == 34)
        #expect(reading.modelScoped?.first?.window.usedPercent == 56)
        #expect(reading.account.email == "a@example.test")

        let argv = try fixture.read("argv").split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        #expect(argv == ClaudeProbeSession.arguments)
        #expect(argv == [
            "--output-format", "stream-json", "--verbose", "--input-format", "stream-json",
            "--tools", "", "--setting-sources=", "--strict-mcp-config", "--no-session-persistence",
            "--settings", #"{"disableAllHooks":true}"#,
        ])

        let env = Dictionary(uniqueKeysWithValues: try fixture.read("env").split(separator: "\n").compactMap { line -> (String, String)? in
            guard let eq = line.firstIndex(of: "=") else { return nil }
            return (String(line[..<eq]), String(line[line.index(after: eq)...]))
        })
        let allowedShellAdded: Set<String> = ["PWD", "SHLVL", "_", "OLDPWD"]
        #expect(Set(env.keys).subtracting(allowedShellAdded) == [
            "PATH", "HOME", "USER", "LOGNAME", "LANG", "TMPDIR", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_AGENT_SDK_CLIENT_APP",
            "CLAUDE_CODE_AUTO_CONNECT_IDE", "CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL", "ENABLE_CLAUDEAI_MCP_SERVERS",
            "DISABLE_AUTOUPDATER",
        ])
        #expect(env["CLAUDE_CONFIG_DIR"] == nil)
        // Regression: the child derives its Keychain account from USER, so a missing USER reads as logged out.
        #expect(env["USER"] == NSUserName())
        #expect(env["LOGNAME"] == NSUserName())
        #expect(env["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(env["CLAUDE_CODE_ENTRYPOINT"] == "sdk-ts")
        #expect(env["CLAUDE_CODE_AUTO_CONNECT_IDE"] == "false")
        #expect(env["ENABLE_CLAUDEAI_MCP_SERVERS"] == "false")
        #expect(env["HOME"] == NSHomeDirectory() || env["HOME"] == String(cString: getpwuid(getuid())!.pointee.pw_dir))
        let cwd = try fixture.read("cwd").trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(env["TMPDIR"].map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path)

        let requests = try fixture.read("requests").split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
        #expect(requests.count == 3)
        #expect(requests[0]["request_id"] as? String == "vigil-1")
        #expect((requests[0]["request"] as? [String: Any])?["subtype"] as? String == "initialize")
        let denial = requests[1]["response"] as? [String: Any]
        #expect(requests[1]["type"] as? String == "control_response")
        #expect(denial?["subtype"] as? String == "error")
        #expect(denial?["request_id"] as? String == "cli-7")
        #expect(requests[2]["request_id"] as? String == "vigil-2")
        #expect((requests[2]["request"] as? [String: Any])?["subtype"] as? String == "get_usage")
        #expect((requests[2]["request"] as? [String: Any])?["skip_behaviors"] as? Bool == true)
        #expect(fixture.temporaryLeftovers().isEmpty)
    }

    @Test("Explicit unsupported-subtype errors mean method unavailable; other errors never do")
    func usageErrorClassification() async throws {
        for (message, expected) in [
            ("Unsupported control request subtype: get_usage", ClaudeUsageError.methodUnavailable),
            ("get_usage is not supported in this context (onGetUsage callback not registered)", .methodUnavailable),
            ("Not logged in · Please run /login", .loginRequired),
            ("usage endpoint returned 429", .limitsUnavailable),
            ("", .limitsUnavailable),
        ] {
            let fixture = try ClaudeFixture(script: ClaudeFixture.initThen(#"printf '%s\n' '{"type":"control_response","response":{"subtype":"error","request_id":"vigil-2","error":"MESSAGE"}}'"#
                .replacingOccurrences(of: "MESSAGE", with: message)))
            defer { fixture.remove() }
            await #expect(throws: expected) { try await fixture.probe().read() }
        }
    }

    /// Not timeout proofs (see `deadline`): each child stays alive and fails at once, and the
    /// wide deadline keeps a loaded run from reporting timed-out instead.
    @Test("Initialize errors, malformed frames, bad IDs and unexpected model output fail the probe")
    func protocolFailures() async throws {
        let cases: [(String, ClaudeUsageError)] = [
            (#"IFS= read -r line; printf '%s\n' '{"type":"control_response","response":{"subtype":"error","request_id":"vigil-1","error":"boom"}}'; sleep 30"#, .protocolFailure),
            (#"IFS= read -r line; printf '%s\n' 'not json'; sleep 30"#, .protocolFailure),
            (#"IFS= read -r line; printf '%s\n' '[1,2]'; sleep 30"#, .protocolFailure),
            (#"IFS= read -r line; printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":1,"response":{}}}'; sleep 30"#, .protocolFailure),
            (#"IFS= read -r line; printf '\377\376{"type":"system"}\n'; sleep 30"#, .protocolFailure),
            (#"IFS= read -r line; printf '%s\n' '{"type":"assistant","message":{}}'; sleep 30"#, .unexpectedActivity),
            (#"IFS= read -r line; printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"vigil-1","response":{"account":{"apiProvider":"bedrock"}}}}'; sleep 30"#, .unsupportedAccount),
        ]
        for (body, expected) in cases {
            let fixture = try ClaudeFixture(script: "#!/bin/sh\n" + body + "\n")
            defer { fixture.remove() }
            await #expect(throws: expected) { try await fixture.probe(deadline: 15).read() }
        }
    }

    @Test("Exit before reply and an unterminated final frame are child-exited")
    func earlyExit() async throws {
        for body in ["exit 0", "exit 7", #"IFS= read -r line; printf '%s' '{"type":"control_resp'; exit 0"#] {
            let fixture = try ClaudeFixture(script: "#!/bin/sh\n" + body + "\n")
            defer { fixture.remove() }
            await #expect(throws: ClaudeUsageError.childExited) { try await fixture.probe().read() }
        }
    }

    @Test("Deadline gives timed-out and reaps the silent child")
    func deadline() async throws {
        let fixture = try ClaudeFixture(script: "#!/bin/sh\nIFS= read -r line\nwhile :; do sleep 1; done\n")
        defer { fixture.remove() }
        let started = ContinuousClock().now
        await #expect(throws: ClaudeUsageError.timedOut) { try await fixture.probe(deadline: 0.3).read() }
        #expect(started.duration(to: ContinuousClock().now) < .seconds(2))
        #expect(fixture.temporaryLeftovers().isEmpty)
    }

    @Test("Production caps are 1 MiB per frame, 4 MiB aggregate and 64 KiB stderr per drain")
    func productionCaps() {
        let limits = ClaudeProbeConfiguration().limits
        #expect(limits.maxLineBytes == 1_048_576)
        #expect(limits.maxStdoutBytes == 4_194_304)
        #expect(limits.maxStderrDrainBytes == 65_536)
    }

    @Test("A frame exactly at the line cap is accepted and one byte over fails")
    func lineCapBoundary() async throws {
        // {"type":"x","p":"<N>"} is 19 bytes plus N; the newline is not counted.
        let cap = 4_096
        for (padding, shouldFail) in [(cap - 19, false), (cap - 18, true)] {
            let frame = #"printf '{"type":"x","p":"'; head -c \#(padding) /dev/zero | tr '\0' a; printf '"}\n'"#
            let fixture = try ClaudeFixture(script: ClaudeFixture.initThen(frame + "\n" + ClaudeFixture.usageReply))
            defer { fixture.remove() }
            var configuration = fixture.configuration()
            configuration.limits.maxLineBytes = cap
            if shouldFail {
                await #expect(throws: ClaudeUsageError.protocolFailure) { try await ClaudeUsageProbe(configuration: configuration).read() }
            } else {
                _ = try await ClaudeUsageProbe(configuration: configuration).read()
            }
        }
    }

    @Test("Aggregate stdout flooding with ignored frames fails; stderr flooding does not stall")
    func flooding() async throws {
        let stdoutFlood = try ClaudeFixture(script: "#!/bin/sh\nIFS= read -r line\nwhile :; do printf '%s\\n' '{\"type\":\"keep_alive\"}'; done\n")
        defer { stdoutFlood.remove() }
        var configuration = stdoutFlood.configuration(deadline: 5)
        configuration.limits.maxStdoutBytes = 64 * 1_024
        await #expect(throws: ClaudeUsageError.protocolFailure) { try await ClaudeUsageProbe(configuration: configuration).read() }

        let stderrFlood = try ClaudeFixture(script: ClaudeFixture.initThen(ClaudeFixture.usageReply, prelude: "yes flood >&2 &"))
        defer { stderrFlood.remove() }
        let reading = try await stderrFlood.probe(deadline: 5).read()
        #expect(reading.fiveHour.window?.usedPercent == 12)
    }

    // MARK: Isolation gate, lock and lifecycle

    @Test("A present managed-policy path fails closed without spawning")
    func managedPolicyGate() async throws {
        let fixture = try ClaudeFixture(script: "#!/bin/sh\nprintf launched > \"$VIGIL_ROOT/marker\"\n")
        defer { fixture.remove() }
        let policy = fixture.root.appendingPathComponent("managed-settings.json")
        try Data("{}".utf8).write(to: policy)
        var configuration = fixture.configuration()
        configuration.managedPolicyPaths = [fixture.root.appendingPathComponent("absent"), policy]
        await #expect(throws: ClaudeUsageError.isolationUnavailable) { try await ClaudeUsageProbe(configuration: configuration).read() }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("marker").path))
        #expect(ClaudeProbeConfiguration.defaultManagedPolicyPaths(userHome: fixture.root).map(\.path).contains("/Library/Application Support/ClaudeCode"))
    }

    @Test("A second config folder is passed exactly as CLAUDE_CONFIG_DIR, with HOME unchanged")
    func configDirectoryEnvironment() async throws {
        let fixture = try ClaudeFixture(script: ClaudeFixture.initThen(ClaudeFixture.usageReply, prelude: "env > \"$VIGIL_ROOT/env\""))
        defer { fixture.remove() }
        let folder = fixture.root.appendingPathComponent("home/.claude-alt", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var configuration = fixture.configuration()
        configuration.configDirectory = URL(fileURLWithPath: folder.path)
        _ = try await ClaudeUsageProbe(configuration: configuration).read()
        let lines = try fixture.read("env").split(separator: "\n").map(String.init)
        #expect(lines.filter { $0.hasPrefix("CLAUDE_CONFIG_DIR=") } == ["CLAUDE_CONFIG_DIR=\(folder.path)"])
        #expect(!folder.path.hasSuffix("/"))
        let home = lines.first { $0.hasPrefix("HOME=") }
        #expect(home == "HOME=\(NSHomeDirectory())" || home == "HOME=\(String(cString: getpwuid(getuid())!.pointee.pw_dir))")
    }

    @Test("A missing config folder fails before spawning and is never created")
    func configDirectoryMissing() async throws {
        let fixture = try ClaudeFixture(script: "#!/bin/sh\nprintf launched > \"$VIGIL_ROOT/marker\"\n")
        defer { fixture.remove() }
        let folder = fixture.root.appendingPathComponent("home/.claude-alt", isDirectory: true)
        var configuration = fixture.configuration()
        configuration.configDirectory = folder
        await #expect(throws: ClaudeUsageError.configFolderMissing) { try await ClaudeUsageProbe(configuration: configuration).read() }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("marker").path))
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        // A regular file in its place is not a folder either.
        try Data().write(to: folder)
        await #expect(throws: ClaudeUsageError.configFolderMissing) { try await ClaudeUsageProbe(configuration: configuration).read() }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("marker").path))
    }

    @Test("A second folder's remote-settings.json fails closed without spawning")
    func configDirectoryManagedPolicy() async throws {
        let fixture = try ClaudeFixture(script: "#!/bin/sh\nprintf launched > \"$VIGIL_ROOT/marker\"\n")
        defer { fixture.remove() }
        let folder = fixture.root.appendingPathComponent("home/.claude-alt", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("remote-settings.json"))
        var configuration = fixture.configuration()
        configuration.configDirectory = folder
        await #expect(throws: ClaudeUsageError.isolationUnavailable) { try await ClaudeUsageProbe(configuration: configuration).read() }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("marker").path))
    }

    @Test("Each config folder has its own lock, so the two accounts never block each other")
    func configDirectoryLocks() async throws {
        let slow = try ClaudeFixture(script: ClaudeFixture.initThen(ClaudeFixture.usageReply, prelude: "sleep 0.4"))
        defer { slow.remove() }
        let folder = slow.root.appendingPathComponent("home/.claude-alt", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = Task { try await slow.probe(deadline: 3).read() }
        try await Task.sleep(for: .milliseconds(100))
        var second = slow.configuration(deadline: 3)
        second.configDirectory = folder
        _ = try await ClaudeUsageProbe(configuration: second).read()
        _ = try await first.value
        #expect(ProbeProcess.lockName(prefix: "claude", canonicalPath: folder.path)
            != ProbeProcess.lockName(prefix: "claude", canonicalPath: slow.root.appendingPathComponent("home/.claude").path))
    }

    @Test("Busy lock fails the second probe only")
    func busyLock() async throws {
        let fixture = try ClaudeFixture(script: ClaudeFixture.initThen(ClaudeFixture.usageReply, prelude: "sleep 0.4"))
        defer { fixture.remove() }
        let first = Task { try await fixture.probe(deadline: 3).read() }
        try await Task.sleep(for: .milliseconds(100))
        await #expect(throws: ClaudeUsageError.busy) { try await fixture.probe().read() }
        _ = try await first.value
    }

    @Test("Early exit gives no SIGPIPE; cancellation before spawn launches nothing")
    func noSIGPIPEAndCancelBeforeSpawn() async throws {
        let dead = try ClaudeFixture(script: "#!/bin/sh\nexit 0\n")
        defer { dead.remove() }
        let error = await #expect(throws: ClaudeUsageError.self) { try await dead.probe().read() }
        #expect(error == .childExited || error == .protocolFailure)

        let fixture = try ClaudeFixture(script: "#!/bin/sh\nprintf launched > \"$VIGIL_ROOT/marker\"\n")
        defer { fixture.remove() }
        let reached = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        var configuration = fixture.configuration()
        configuration.beforeSpawn = { reached.signal(); proceed.wait() }
        let task = Task { try await ClaudeUsageProbe(configuration: configuration).read() }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { reached.wait(); continuation.resume() }
        }
        task.cancel()
        proceed.signal()
        await #expect(throws: ClaudeUsageError.cancelled) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("marker").path))
    }

    @Test("Cancellation TERMs a default child and KILLs a TERM-ignoring group with its grandchild")
    func terminationAndDescendants() async throws {
        let fixture = try ClaudeFixture(script: #"""
        #!/bin/sh
        trap '' TERM
        (trap '' TERM; sleep 60) &
        printf '%s' "$!" > "$VIGIL_ROOT/descendant"
        IFS= read -r line
        while :; do sleep 1; done
        """#)
        defer { fixture.remove() }
        let task = Task { try await fixture.probe(deadline: 5, termGrace: 0.1).read() }
        let pid = try await fixture.waitForDescendant()
        task.cancel()
        _ = try? await task.value
        for _ in 0..<50 where kill(pid, 0) == 0 { usleep(10_000) }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(fixture.temporaryLeftovers().isEmpty)
    }

    @Test("Termination stops waiting once the group has exited: cancel and normal cleanup skip the unused grace")
    func terminationSkipsUnusedGrace() async throws {
        // The cancel handler runs on the cancelling thread, the main actor in the usage stores.
        let running = try ClaudeFixture(script: #"""
        #!/bin/sh
        printf '%s' "$$" > "$VIGIL_ROOT/descendant"
        IFS= read -r line
        while :; do sleep 1; done
        """#)
        defer { running.remove() }
        let task = Task { try await running.probe(deadline: 10, exitGrace: 2, termGrace: 2).read() }
        _ = try await running.waitForDescendant()
        let cancelled = ContinuousClock().now
        task.cancel()
        #expect(cancelled.duration(to: ContinuousClock().now) < .seconds(1))
        _ = try? await task.value

        // A leader that exits on EOF leaves only its zombie in the group; nothing is left to TERM.
        let finishing = try ClaudeFixture(script: ClaudeFixture.initThen(ClaudeFixture.usageReply))
        defer { finishing.remove() }
        let started = ContinuousClock().now
        _ = try await finishing.probe(exitGrace: 2, termGrace: 2).read()
        #expect(started.duration(to: ContinuousClock().now) < .seconds(1.5))
    }

    @Test("Normal completion waits for EOF exit, then cleans the inherited group")
    func eofGraceAndGroupCleanup() async throws {
        let fixture = try ClaudeFixture(script: ClaudeFixture.initThen(ClaudeFixture.usageReply, prelude: #"(trap '' TERM HUP; sleep 60) </dev/null >/dev/null 2>&1 & printf '%s' "$!" > "$VIGIL_ROOT/descendant""#))
        defer { fixture.remove() }
        let started = ContinuousClock().now
        _ = try await fixture.probe(exitGrace: 2, termGrace: 0.1).read()
        // The leader exits on EOF, so the 2 s grace is not spent.
        #expect(started.duration(to: ContinuousClock().now) < .seconds(1.5))
        let pid = try #require(pid_t(try fixture.read("descendant")))
        for _ in 0..<50 where kill(pid, 0) == 0 { usleep(10_000) }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test("Quit preempts the EOF grace and while awaiting a reply")
    func quitPreemptsGrace() async throws {
        // Replies, then ignores EOF so normal cleanup would wait the full 5 s grace.
        let lingering = try ClaudeFixture(script: ClaudeFixture.initThen(ClaudeFixture.usageReply + "\nprintf done > \"$VIGIL_ROOT/replied\"\nwhile :; do sleep 0.1; done"))
        defer { lingering.remove() }
        let probe = lingering.probe(deadline: 10, exitGrace: 5, termGrace: 0.2)
        let task = Task { try await probe.read() }
        for _ in 0..<300 where !FileManager.default.fileExists(atPath: lingering.root.appendingPathComponent("replied").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        let quit = ContinuousClock().now
        probe.stopForTermination()
        _ = try? await task.value
        #expect(quit.duration(to: ContinuousClock().now) < .seconds(1.6))
        #expect(lingering.temporaryLeftovers().isEmpty)

        let silent = try ClaudeFixture(script: "#!/bin/sh\nIFS= read -r line\nprintf up > \"$VIGIL_ROOT/replied\"\nwhile :; do sleep 0.1; done\n")
        defer { silent.remove() }
        let silentProbe = silent.probe(deadline: 10, exitGrace: 5, termGrace: 0.2)
        let silentTask = Task { try await silentProbe.read() }
        for _ in 0..<300 where !FileManager.default.fileExists(atPath: silent.root.appendingPathComponent("replied").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let silentQuit = ContinuousClock().now
        silentProbe.stopForTermination()
        await #expect(throws: ClaudeUsageError.self) { try await silentTask.value }
        #expect(silentQuit.duration(to: ContinuousClock().now) < .seconds(1.6))
    }

    @Test("A stalled Claude probe does not delay a concurrent Codex probe")
    func claudeStallDoesNotDelayCodex() async throws {
        let claude = try ClaudeFixture(script: "#!/bin/sh\nIFS= read -r line\nwhile :; do sleep 1; done\n")
        defer { claude.remove() }
        let codexScript = claude.root.appendingPathComponent("fake-codex")
        try #"""
        #!/bin/sh
        IFS= read -r line
        printf '{"id":1,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
        IFS= read -r line; IFS= read -r line
        printf '%s\n' '{"id":2,"result":{"account":{"type":"chatgpt","email":"a@example.test"}}}'
        IFS= read -r line
        printf '%s\n' '{"id":3,"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":5,"windowDurationMins":300}}}}'
        """#.write(to: codexScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codexScript.path)
        try FileManager.default.createDirectory(at: claude.root.appendingPathComponent("home/.codex"), withIntermediateDirectories: true)
        let codex = CodexUsageProbe(configuration: CodexProbeConfiguration(
            executableURL: codexScript, userHome: claude.root.appendingPathComponent("home"),
            lockDirectory: claude.root.appendingPathComponent("locks"), temporaryRoot: claude.root.appendingPathComponent("tmp"),
            deadline: 5, exitGrace: 0.05, termGrace: 0.1
        ))
        let stalled = Task { try await claude.probe(deadline: 10).read() }
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock().now
        let snapshot = try await codex.read(account: .codex)
        #expect(snapshot.fiveHour?.usedPercent == 5)
        // Well under the stalled Claude probe's 10 s deadline, with room for a loaded machine.
        #expect(started.duration(to: ContinuousClock().now) < .seconds(4))
        stalled.cancel()
        _ = try? await stalled.value
    }
}

final class ClaudeFixture: @unchecked Sendable {
    static let usageReply = #"printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"vigil-2","response":{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":12,"resets_at":null}}}}}'"#

    /// A script that runs `prelude`, answers initialize for a first-party subscriber, reads the
    /// usage request, runs `body`, then exits on EOF.
    static func initThen(_ body: String, prelude: String = "") -> String {
        let initReply = #"printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"vigil-1","response":{"account":{"email":"a@example.test","subscriptionType":"max","apiProvider":"firstParty"}}}}'"#
        return "#!/bin/sh\n\(prelude)\nIFS= read -r line\n\(initReply)\nIFS= read -r line\n\(body)\nIFS= read -r line || exit 0\n"
    }

    let root: URL
    let executable: URL?

    init(script: String?) throws {
        var template = Array("/private/tmp/vigil-claude-tests-XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw ClaudeUsageError.protocolFailure }
        let end = template.firstIndex(of: 0) ?? template.endIndex
        root = URL(fileURLWithPath: String(decoding: template[..<end].map(UInt8.init(bitPattern:)), as: UTF8.self), isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
        if let script {
            let url = root.appendingPathComponent("fake-claude")
            try script.replacingOccurrences(of: "$VIGIL_ROOT", with: root.path).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            executable = url
        } else {
            executable = nil
        }
    }

    /// The default deadline only bounds a failing run: stubs reply at once, but a loaded
    /// parallel `swift test` can delay a shell stub past 1 s. Timeout proofs pass their own.
    func configuration(injected: Bool = true, deadline: TimeInterval = 5, exitGrace: TimeInterval = 0.05, termGrace: TimeInterval = 0.1) -> ClaudeProbeConfiguration {
        var configuration = ClaudeProbeConfiguration(
            executableURL: injected ? executable : nil,
            userHome: root.appendingPathComponent("home"),
            lockDirectory: root.appendingPathComponent("locks"),
            temporaryRoot: root.appendingPathComponent("tmp"),
            deadline: deadline,
            exitGrace: exitGrace,
            termGrace: termGrace,
            managedPolicyPaths: []
        )
        configuration.systemCandidates = []
        return configuration
    }

    func probe(deadline: TimeInterval = 5, exitGrace: TimeInterval = 0.05, termGrace: TimeInterval = 0.1) -> ClaudeUsageProbe {
        ClaudeUsageProbe(configuration: configuration(deadline: deadline, exitGrace: exitGrace, termGrace: termGrace))
    }

    @discardableResult
    func writeExecutable(_ relative: String, _ contents: String) throws -> URL {
        let url = root.appendingPathComponent("home").appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    func installMachO(version: String) throws -> URL {
        let url = root.appendingPathComponent("home/.local/share/claude/versions/\(version)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: url.path)
        return url
    }

    func link(_ relative: String, to target: URL) throws {
        let url = root.appendingPathComponent("home").appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
    }

    func read(_ name: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    func temporaryLeftovers() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("tmp").path)) ?? []
    }

    func waitForDescendant() async throws -> pid_t {
        for _ in 0..<200 {
            if let text = try? read("descendant"), let pid = pid_t(text) { return pid }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw ClaudeUsageError.timedOut
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
