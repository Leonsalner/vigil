import Darwin
import Foundation
import Testing
@testable import Vigil

// B52: disposable shell children only. Reuse the probe suite's fixture and never resolve a live CLI.
private func huntCodex(_ fixture: ClaudeFixture, deadline: TimeInterval = 5) throws -> CodexUsageProbe {
    guard let executable = fixture.executable else { throw CodexUsageError.executableUnavailable }
    try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("home/.codex"), withIntermediateDirectories: true)
    return CodexUsageProbe(configuration: CodexProbeConfiguration(
        executableURL: executable, userHome: fixture.root.appendingPathComponent("home"),
        lockDirectory: fixture.root.appendingPathComponent("locks"), temporaryRoot: fixture.root.appendingPathComponent("tmp"),
        deadline: deadline, exitGrace: 0, termGrace: 0.05
    ))
}

private let huntHandshake = #"""
IFS= read -r line
printf '{"id":1,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
IFS= read -r line
IFS= read -r line
printf '%s\n' '{"id":2,"result":{"account":{"type":"chatgpt","email":"a@example.test"}}}'
IFS= read -r line
"""#

private func huntUseScript(_ consume: String) -> String {
    "#!/bin/sh\n" + huntHandshake + "\n" + """
    printf '%s\\n' '\(CodexUsageProbeTests.preflight)'
    IFS= read -r line || exit 0
    printf '%s\\n' "$line" >> "$VIGIL_ROOT/consume"
    \(consume)
    IFS= read -r line || exit 0
    printf '%s\\n' "$line" >> "$VIGIL_ROOT/after-consume"
    printf '%s\\n' '\(CodexUsageProbeTests.final)'
    while IFS= read -r line; do printf '%s\\n' "$line" >> "$VIGIL_ROOT/after-consume"; done
    """
}

private func huntRequest() -> CodexResetRequest {
    CodexResetRequest(account: .codex, expectedIdentity: "id:acct-a", creditID: "cr-soon", expiry: nil)
}

private final class HuntCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    var isFinished: Bool { lock.withLock { finished } }
    func finish() { lock.withLock { finished = true } }
}

@Suite("B52 probe adversarial checks", .serialized)
struct BugHuntProbeTests {
    @Test("Consume ignores unrelated and duplicate frames, and is sent exactly once")
    func consumeInterleavedReplies() async throws {
        let fixture = try ClaudeFixture(script: huntUseScript(#"""
        printf '%s\n' '{"method":"account/rateLimits/updated","params":{}}'
        printf '%s\n' '{"id":999,"result":{"outcome":"noCredit"}}'
        printf '%s\n' '{"id":4,"result":{"outcome":"reset"}}'
        printf '%s\n' '{"id":4,"result":{"outcome":"noCredit"}}'
        """#))
        defer { fixture.remove() }
        let report = await (try huntCodex(fixture)).useReset(huntRequest())
        #expect(report.outcome == .reset)
        #expect(report.reading?.bankedResets?.count == 1)
        #expect(try fixture.read("consume").split(separator: "\n").count == 1)
        let after = try fixture.read("after-consume")
        #expect(after.split(separator: "\n").count == 1)
        #expect(!after.contains("consume"))
    }

    @Test("Fractional response IDs must not acknowledge a reset")
    func fractionalConsumeID() async throws {
        let fixture = try ClaudeFixture(script: huntUseScript(#"""
        printf '%s\n' '{"id":4.75,"result":{"outcome":"reset"}}'
        printf '%s\n' '{"id":4,"result":{"outcome":"surprise"}}'
        """#))
        defer { fixture.remove() }
        let report = await (try huntCodex(fixture)).useReset(huntRequest())
        #expect(try fixture.read("consume").split(separator: "\n").count == 1)
        #expect(report.outcome == .unknown)
    }

    @Test("Cancellation after consume gives unknown and never resends")
    func cancelAfterConsume() async throws {
        let fixture = try ClaudeFixture(script: huntUseScript(#"IFS= read -r gate < "$VIGIL_ROOT/gate""#))
        defer { fixture.remove() }
        #expect(mkfifo(fixture.root.appendingPathComponent("gate").path, 0o600) == 0)
        let probe = try huntCodex(fixture)
        let task = Task { await probe.useReset(huntRequest()) }
        defer { task.cancel() }
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("consume").path), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        let consumed = try fixture.read("consume")
        task.cancel()
        let report = await task.value
        #expect(report.outcome == .unknown)
        #expect(consumed.split(separator: "\n").count == 1)
        #expect(try fixture.read("consume") == consumed)
        #expect(fixture.temporaryLeftovers().isEmpty)
    }

    @Test("Malformed Codex JSON fails safely and cleans its child directory")
    func malformedCodexJSON() async throws {
        let fixture = try ClaudeFixture(script: "#!/bin/sh\n" + huntHandshake + "\nprintf '%s\\n' '{broken'\nIFS= read -r line\n")
        defer { fixture.remove() }
        let probe = try huntCodex(fixture)
        await #expect(throws: (any Error).self) { try await probe.read(account: .codex) }
        #expect(fixture.temporaryLeftovers().isEmpty)
    }

    @Test("Boolean JSON ID is not initialize ID 1")
    func booleanInitializeID() async throws {
        let script = "#!/bin/sh\n" + huntHandshake.replacingOccurrences(of: #""id":1"#, with: #""id":true"#)
            + "\nprintf '%s\\n' '\(CodexUsageProbeTests.preflight)'\nIFS= read -r line\n"
        let fixture = try ClaudeFixture(script: script)
        defer { fixture.remove() }
        let probe = try huntCodex(fixture)
        await #expect(throws: CodexUsageError.protocolFailure) { try await probe.read(account: .codex) }
    }

    @Test("Stale lock files do not block; a held lock does; release permits reacquisition")
    func staleAndHeldLocks() throws {
        let fixture = try ClaudeFixture(script: nil)
        defer { fixture.remove() }
        let directory = fixture.root.appendingPathComponent("locks")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("obsolete PID 999999\n".utf8).write(to: directory.appendingPathComponent("probe.lock"))
        let first = ProbeProcess(temporaryRoot: fixture.root)
        let second = ProbeProcess(temporaryRoot: fixture.root)
        defer { first.releaseLock(); second.releaseLock() }
        try first.acquireLock(directory: directory, name: "probe.lock")
        #expect(throws: ProbeProcess.Failure.busy) { try second.acquireLock(directory: directory, name: "probe.lock") }
        first.releaseLock()
        try second.acquireLock(directory: directory, name: "probe.lock")
    }

    @Test("A full stdin pipe respects the supplied write deadline")
    func blockedWriteDeadline() throws {
        let fixture = try ClaudeFixture(script: #"""
        #!/bin/sh
        IFS= read -r gate < "$VIGIL_ROOT/gate"
        """#)
        defer { fixture.remove() }
        #expect(mkfifo(fixture.root.appendingPathComponent("gate").path, 0o600) == 0)
        let process = ProbeProcess(temporaryRoot: fixture.root.appendingPathComponent("tmp"))
        try process.spawn(executable: try #require(fixture.executable), arguments: [], environment: { _ in [] })
        defer { process.cleanup(exitGrace: 0, termGrace: 0.05) }
        #expect(throws: ProbeProcess.Failure.writeTimedOut) {
            try process.writeLine(["padding": String(repeating: "x", count: 2_000_000)], deadline: .now.advanced(by: .milliseconds(100)))
        }
    }

    @Test("Codex's deadline must bound a server-request rejection to a child that stopped reading")
    func codexBackpressureDeadline() async throws {
        let requestID = String(repeating: "a", count: 200_000)
        let fixture = try ClaudeFixture(script: """
        #!/bin/sh
        IFS= read -r line
        printf '%s\\n' '{"id":"\(requestID)","method":"server/request"}'
        printf ready > "$VIGIL_ROOT/ready"
        IFS= read -r gate < "$VIGIL_ROOT/gate"
        """)
        defer { fixture.remove() }
        #expect(mkfifo(fixture.root.appendingPathComponent("gate").path, 0o600) == 0)
        let probe = try huntCodex(fixture, deadline: 5)
        let completion = HuntCompletion()
        let task = Task {
            defer { completion.finish() }
            return try await probe.read(account: .codex)
        }
        defer { task.cancel() }
        let end = ContinuousClock.now.advanced(by: .seconds(10))
        while !FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("ready").path), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try fixture.read("ready")
        // Start measuring after the stub finished its frame, so shell launch latency is excluded.
        try await Task.sleep(for: .seconds(6))
        #expect(completion.isFinished)
        task.cancel()
        _ = try? await task.value
        #expect(fixture.temporaryLeftovers().isEmpty)
    }

    @Test("A cancelled process must not send another protocol message")
    func writeAfterCancellation() throws {
        let fixture = try ClaudeFixture(script: "#!/bin/sh\ncat > \"$VIGIL_ROOT/input\"\n")
        defer { fixture.remove() }
        let process = ProbeProcess(temporaryRoot: fixture.root.appendingPathComponent("tmp"))
        try process.spawn(executable: try #require(fixture.executable), arguments: [], environment: { _ in ["PATH=/usr/bin:/bin"] })
        defer { process.cleanup(exitGrace: 0, termGrace: 0.05) }
        process.markCancelled()
        #expect(throws: ProbeProcess.Failure.cancelled) {
            try process.writeLine(["method": "must-not-send"], deadline: .now.advanced(by: .seconds(5)))
        }
    }

    @Test("Codex reads a final frame longer than one 16 KiB read when the child exits at once")
    func codexLongFinalFrame() async throws {
        let padded = CodexUsageProbeTests.preflight.replacingOccurrences(of: #"{"id":3,"#, with: #"{"id":3,"padding":"\#(String(repeating: "a", count: 40_000))","#)
        let fixture = try ClaudeFixture(script: "#!/bin/sh\n" + huntHandshake + "\nprintf '%s\\n' '\(padded)'\nexit 0\n")
        defer { fixture.remove() }
        let snapshot = try await (try huntCodex(fixture)).read(account: .codex)
        #expect(snapshot.bankedResets?.count == 2)
    }

    @Test("Claude reads a final frame longer than one 16 KiB read when the child exits at once")
    func claudeLongFinalFrame() async throws {
        let padded = ClaudeFixture.usageReply.replacingOccurrences(
            of: #"{"type":"control_response","#, with: #"{"type":"control_response","padding":"\#(String(repeating: "a", count: 40_000))","#)
        let fixture = try ClaudeFixture(script: ClaudeFixture.initThen(padded + "\nexit 0"))
        defer { fixture.remove() }
        let reading = try await fixture.probe().read()
        #expect(reading.fiveHour.window?.usedPercent == 12)
    }

    @Test("Cancelling a use before the consume is written reports not sent and writes no consume")
    func cancelBeforeConsume() async throws {
        // The preflight reply waits on a gate, so the cancel lands before any consume.
        let script = "#!/bin/sh\n" + huntHandshake + #"""

        IFS= read -r gate < "$VIGIL_ROOT/gate"
        printf '%s\n' "$line" >> "$VIGIL_ROOT/consume"
        """#
        let fixture = try ClaudeFixture(script: script)
        defer { fixture.remove() }
        #expect(mkfifo(fixture.root.appendingPathComponent("gate").path, 0o600) == 0)
        let probe = try huntCodex(fixture)
        let task = Task { await probe.useReset(huntRequest()) }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        let report = await task.value
        #expect(report.outcome == .notSent(.cancelled))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("consume").path))
        #expect(fixture.temporaryLeftovers().isEmpty)
    }

    @Test("Response IDs match only as exact integers")
    func exactResponseIDs() throws {
        func id(_ json: String) throws -> Int? {
            codexResponseID((try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["id"])
        }
        #expect(try id(#"{"id":4}"#) == 4)
        #expect(try id(#"{"id":4.75}"#) == nil)
        #expect(try id(#"{"id":true}"#) == nil)
        #expect(try id(#"{"id":"4"}"#) == nil)
        #expect(try id(#"{"id":1e30}"#) == nil)
    }
}
