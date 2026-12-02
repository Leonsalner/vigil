import Darwin
import Foundation
import Testing
@testable import Vigil

private struct DevinProbeFixture {
    let root: URL
    var executable: URL { root.appendingPathComponent("devin") }
    var temporaryRoot: URL { root.appendingPathComponent("tmp") }

    init(_ body: String) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-fake-devin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try ("#!/bin/sh\n" + body + "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func configuration(deadline: TimeInterval = 5) -> DevinProbeConfiguration {
        .init(executableURL: executable, userHome: root, temporaryRoot: temporaryRoot,
              lockDirectory: root.appendingPathComponent("locks"), deadline: deadline)
    }

    func read(_ name: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    func pid(_ name: String) -> pid_t? {
        (try? read(name)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    func expectGone(_ pid: pid_t) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while kill(pid, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    func expectCleanTemporaryRoot() throws {
        #expect(try FileManager.default.contentsOfDirectory(atPath: temporaryRoot.path).isEmpty)
    }
}

struct DevinUsageProbeTests {
    @Test func exactArgumentsEnvironmentEmptyDirectoryAndEOF() async throws {
        let fixture = try DevinProbeFixture("""
        test -z "$(ls -A)" || exit 1
        test "$(pwd -P)" = "$(cd "$TMPDIR" && pwd -P)" || exit 2
        test "$(stat -f %Lp .)" = 700 || exit 3
        cat > "$HOME/stdin"
        printf '%s\\n' "$@" > "$HOME/argv"
        env > "$HOME/env"
        echo $$ > "$HOME/leader"
        head -c 5000000 /dev/zero
        head -c 5000000 /dev/zero >&2
        """)
        defer { fixture.remove() }
        // Both pipes carry more than 4 MB, including turns where the reader waits for a writer.
        let config = fixture.configuration(deadline: 12)
        try await DevinUsageProbe(configuration: config).refresh()
        #expect(try fixture.read("stdin").isEmpty)
        #expect(try fixture.read("argv").split(separator: "\n").map(String.init) ==
                ["list", "--format", "json", "--process-model", "in-process"])
        let env = try fixture.read("env").split(separator: "\n")
        let keys = Set(env.compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) })
        let expected = Set(["HOME", "USER", "LOGNAME", "LANG", "PATH", "TMPDIR"])
        #expect(expected.isSubset(of: keys))
        #expect(keys.subtracting(expected).isSubset(of: ["PWD", "SHLVL", "_"]))
        #expect(env.contains("HOME=\(fixture.root.path)"))
        #expect(env.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
        #expect(env.contains("LANG=en_US.UTF-8"))
        try fixture.expectCleanTemporaryRoot()
        try await fixture.expectGone(#require(fixture.pid("leader")))
        // The lock is reusable after success.
        let next = ProbeProcess(temporaryRoot: fixture.temporaryRoot)
        let lockName = ProbeProcess.lockName(prefix: "devin", canonicalPath: fixture.root.resolvingSymlinksInPath().path)
        try next.acquireLock(directory: #require(config.lockDirectory), name: lockName)
        next.releaseLock()
    }

    @Test func resolverAndLockContention() async throws {
        let fixture = try DevinProbeFixture("exit 0")
        defer { fixture.remove() }
        let localBin = fixture.root.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true)
        let link = localBin.appendingPathComponent("devin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.executable)
        var config = fixture.configuration()
        config.executableURL = nil
        #expect(try DevinUsageProbe.resolve(config) == fixture.executable.resolvingSymlinksInPath())
        config.executableURL = localBin
        await #expect(throws: DevinUsageProbe.Failure.executableUnavailable) {
            try await DevinUsageProbe(configuration: config).refresh()
        }
        config.executableURL = localBin.appendingPathComponent("missing")
        await #expect(throws: DevinUsageProbe.Failure.executableUnavailable) {
            try await DevinUsageProbe(configuration: config).refresh()
        }
        config.executableURL = fixture.executable
        let process = ProbeProcess(temporaryRoot: fixture.temporaryRoot)
        let lockName = ProbeProcess.lockName(prefix: "devin", canonicalPath: fixture.root.resolvingSymlinksInPath().path)
        try process.acquireLock(directory: #require(config.lockDirectory), name: lockName)
        defer { process.releaseLock() }
        await #expect(throws: ProbeProcess.Failure.busy) {
            try await DevinUsageProbe(configuration: config).refresh()
        }
    }

    @Test func nonzeroExitIsAFailedAttempt() async throws {
        let fixture = try DevinProbeFixture("printf ignored; exit 7")
        defer { fixture.remove() }
        await #expect(throws: ProbeProcess.Failure.childExited) {
            try await DevinUsageProbe(configuration: fixture.configuration()).refresh()
        }
        try fixture.expectCleanTemporaryRoot()
    }

    @Test(arguments: [
        "sleep 30",
        "while :; do printf noisy; printf noisy >&2; done",
        "sleep 30 & exit 0"
    ])
    func deadlineCoversQuietNoisyAndInheritedPipes(_ command: String) async throws {
        let fixture = try DevinProbeFixture("echo $$ > \"$HOME/leader\"\n" + command)
        defer { fixture.remove() }
        // Leave enough time for the shell fixture to start under a parallel test run.
        let probe = DevinUsageProbe(configuration: fixture.configuration(deadline: 2))
        let start = ContinuousClock.now
        await #expect(throws: DevinUsageProbe.Failure.timedOut) { try await probe.refresh() }
        #expect(start.duration(to: .now) < .seconds(4))
        try await fixture.expectGone(#require(fixture.pid("leader")))
        try fixture.expectCleanTemporaryRoot()
    }

    @Test func removesDescendantAfterLeaderExitsAndPipesClose() async throws {
        let fixture = try DevinProbeFixture("""
        sleep 30 </dev/null >/dev/null 2>&1 &
        echo $! > "$HOME/child"
        exit 0
        """)
        defer { fixture.remove() }
        try await DevinUsageProbe(configuration: fixture.configuration()).refresh()
        try await fixture.expectGone(#require(fixture.pid("child")))
        try fixture.expectCleanTemporaryRoot()
    }

    @Test(arguments: [false, true])
    func cancellingOrTerminatingCleansTheProcessGroup(_ terminating: Bool) async throws {
        let fixture = try DevinProbeFixture("""
        echo $$ > "$HOME/leader"
        sleep 30 &
        echo $! > "$HOME/child"
        wait
        """)
        defer { fixture.remove() }
        let probe = DevinUsageProbe(configuration: fixture.configuration(deadline: 10))
        let task = Task { try await probe.refresh() }
        defer { task.cancel() }
        let startDeadline = ContinuousClock.now + .seconds(5)
        while fixture.pid("child") == nil, ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let child = try #require(fixture.pid("child"))
        let leader = try #require(fixture.pid("leader"))
        if terminating {
            probe.stopForTermination()
            #expect(kill(leader, 0) == -1 && errno == ESRCH)
        } else {
            task.cancel()
        }
        await #expect(throws: ProbeProcess.Failure.cancelled) { try await task.value }
        try await fixture.expectGone(child)
        try await fixture.expectGone(leader)
        try fixture.expectCleanTemporaryRoot()
        if terminating {
            await #expect(throws: ProbeProcess.Failure.cancelled) { try await probe.refresh() }
        }
    }
}
