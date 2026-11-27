import Darwin
import Foundation
import Testing
@testable import Vigil

private struct AgyFixture {
    let directory: URL
    let executable: URL
    init(_ body: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-fake-agy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        executable = directory.appendingPathComponent("agy")
        try ("#!/bin/sh\n" + body.replacingOccurrences(of: "FIXTURE", with: directory.path) + "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    func configuration(deadline: TimeInterval = 3) -> AntigravityProbeConfiguration {
        var config = AntigravityProbeConfiguration(executableURL: executable)
        config.userHome = directory
        config.lockDirectory = directory.appendingPathComponent("locks")
        config.temporaryRoot = directory.appendingPathComponent("tmp")
        config.deadline = deadline
        return config
    }
    func read(_ file: String) throws -> String { try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8) }
    static let success = #"{"status":"SUCCESS","num_turns":0,"conversation_id":"","command":{"name":"usage","data":{"groups":[]}}}"#
}

@Suite("Antigravity fake child", .serialized)
struct AntigravityUsageProbeTests {
    @Test func exactArgumentsEnvironmentAndEOF() async throws {
        let fixture = try AgyFixture("""
        printf '%s\\n' "$@" > 'FIXTURE/argv'
        env > 'FIXTURE/env'
        pwd > 'FIXTURE/cwd'
        echo $$ > 'FIXTURE/pid'
        read line && exit 9
        printf '%s' '\(AgyFixture.success)'
        """)
        defer { fixture.remove() }
        let reading = try await AntigravityUsageProbe(configuration: fixture.configuration()).read()
        #expect(reading.buckets.isEmpty)
        #expect(try fixture.read("argv").split(separator: "\n").map(String.init) == AntigravityUsageProbe.arguments)
        #expect(AntigravityUsageProbe.arguments == ["-p", "/usage", "--output-format", "json", "--mode", "plan", "--sandbox", "--print-timeout", "45s"])
        let env = try fixture.read("env")
        #expect(env.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
        #expect(!env.contains("TOKEN=") && !env.contains("CODEX_HOME=") && !env.contains("CLAUDE_CONFIG_DIR="))
        #expect(env.contains("HOME=\(fixture.directory.path)"))
        let cwd = try fixture.read("cwd").trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!FileManager.default.fileExists(atPath: cwd))
        let pid = try #require(Int32(fixture.read("pid").trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(waitpid(pid, nil, WNOHANG) == -1 && errno == ECHILD)
        // A second read also proves the home-scoped lock was released.
        _ = try await AntigravityUsageProbe(configuration: fixture.configuration()).read()
    }
    @Test(arguments: ["exit", "garbage", "oversize", "timeout", "stderr", "activity", "turn-and-exit", "conversation-and-exit"])
    func rejectionAndCleanup(_ scenario: String) async throws {
        let body: String
        let expected: AntigravityUsageError
        switch scenario {
        case "exit": body = "printf '%s' '\(AgyFixture.success)'; exit 4"; expected = .childExited
        case "garbage": body = "printf '%s' '\(AgyFixture.success) trailing'"; expected = .protocolFailure
        case "stderr": body = "while :; do printf error >&2; done"; expected = .timedOut
        case "oversize": body = "head -c 1100000 /dev/zero"; expected = .protocolFailure
        case "activity": body = "printf '%s' '\(AgyFixture.success.replacingOccurrences(of: "\"num_turns\":0", with: "\"num_turns\":1"))'"; expected = .unexpectedActivity
        case "turn-and-exit":
            body = "printf '%s' '{\"num_turns\":1}'; exit 4"
            expected = .unexpectedActivity
        case "conversation-and-exit":
            body = "printf '%s' '{\"conversation_id\":\"fixture\"}'; exit 4"
            expected = .unexpectedActivity
        default: body = "sleep 5"; expected = .timedOut
        }
        let fixture = try AgyFixture(body); defer { fixture.remove() }
        let probe = AntigravityUsageProbe(configuration: fixture.configuration(deadline: (scenario == "timeout" || scenario == "stderr") ? 0.2 : 3))
        await #expect(throws: expected) { try await probe.read() }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: fixture.directory.appendingPathComponent("tmp").path)) ?? []
        #expect(files.isEmpty)
    }
    @Test func cancellationKillsDescendantAndReleasesLock() async throws {
        let fixture = try AgyFixture("""
        sleep 30 &
        echo $! > 'FIXTURE/child'
        echo $$ > 'FIXTURE/leader'
        wait
        """)
        defer { fixture.remove() }
        let probe = AntigravityUsageProbe(configuration: fixture.configuration(deadline: 40))
        let task = Task { try await probe.read() }
        let end = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("child").path), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await #expect(throws: AntigravityUsageError.cancelled) { try await task.value }
        let child = try #require(Int32(fixture.read("child").trimmingCharacters(in: .whitespacesAndNewlines)))
        let leader = try #require(Int32(fixture.read("leader").trimmingCharacters(in: .whitespacesAndNewlines)))
        // A killed grandchild is reparented and reaped by launchd shortly after; allow for that.
        let gone = ContinuousClock.now + .seconds(2)
        while kill(child, 0) == 0, ContinuousClock.now < gone { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kill(child, 0) == -1 && errno == ESRCH)
        #expect(kill(leader, 0) == -1 && errno == ESRCH)
        #expect(waitpid(leader, nil, WNOHANG) == -1 && errno == ECHILD)
    }
    @Test func resolverAndBusy() async throws {
        let fixture = try AgyFixture("sleep 5"); defer { fixture.remove() }
        let link = fixture.directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.executable)
        var config = fixture.configuration(); config.executableURL = link
        #expect(try AntigravityUsageProbe.resolve(config) == fixture.executable.resolvingSymlinksInPath())
        config.executableURL = nil; config.systemCandidates = []; config.searchPath = ":.:\(fixture.directory.path)"
        #expect(try AntigravityUsageProbe.resolve(config) == fixture.executable.resolvingSymlinksInPath())
        let lock = ProbeProcess(temporaryRoot: fixture.directory)
        try lock.acquireLock(directory: fixture.directory.appendingPathComponent("locks"), name: ProbeProcess.lockName(prefix: "antigravity", canonicalPath: fixture.directory.resolvingSymlinksInPath().path))
        defer { lock.releaseLock() }
        await #expect(throws: AntigravityUsageError.busy) { try await AntigravityUsageProbe(configuration: fixture.configuration()).read() }
    }
}
