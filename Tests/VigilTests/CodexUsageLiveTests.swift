import Darwin
import Foundation
import Testing
@testable import Vigil

@Suite("Codex usage live acceptance")
struct CodexUsageLiveTests {
    @Test(
        "Both approved real homes return independent quota snapshots",
        .enabled(if: ProcessInfo.processInfo.environment["VIGIL_LIVE_CODEX"] == "1")
    )
    func bothRealHomes() async throws {
        let probe = CodexUsageProbe()
        let started = ContinuousClock().now
        async let first = probe.read(account: .codex)
        async let second = probe.read(account: .codex2)
        let snapshots = try await [first, second]
        let elapsed = started.duration(to: ContinuousClock().now)

        for (account, snapshot) in zip(CodexAccountID.allCases, snapshots) {
            print("LIVE_CODEX account=\(account.rawValue) home=\(account.homeURL()?.path ?? "chosen in Settings") version=\(snapshot.codexVersion ?? "unknown") received=\(snapshot.receivedAt.ISO8601Format()) fiveHour=\(format(snapshot.fiveHour)) weekly=\(format(snapshot.weekly)) identityPresent=\(identity(snapshot) != nil)")
        }
        let identities = snapshots.map(identity)
        let classification = identities.allSatisfy { $0 != nil }
            ? (identities[0] == identities[1] ? "same" : "distinct")
            : "unverified"
        print("LIVE_CODEX elapsed=\(elapsed) identityClassification=\(classification)")
    }

    @Test(
        "Terminating one owned real-home probe leaves the other usable",
        .enabled(if: ProcessInfo.processInfo.environment["VIGIL_LIVE_FAILURE"] == "1")
    )
    func terminateOneRealProbe() async throws {
        let probe = CodexUsageProbe()
        var terminatedPID: pid_t?

        for _ in 0..<3 where terminatedPID == nil {
            let task = Task { try await probe.read(account: .codex2) }
            if let pid = await ownedCodexChild() {
                #expect(getpgid(pid) == pid)
                print("LIVE_FAILURE account=codex2 pid=\(pid) pgid=\(getpgid(pid)) path=\(processPath(pid))")
                #expect(killpg(pid, SIGTERM) == 0)
                terminatedPID = pid
            }
            do {
                _ = try await task.value
            } catch {
                print("LIVE_FAILURE codex2Result=\(String(describing: error))")
            }
        }

        let pid = try #require(terminatedPID)
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        let survivor = try await probe.read(account: .codex)
        print("LIVE_FAILURE codexResult=success received=\(survivor.receivedAt.ISO8601Format())")
    }

    @Test(
        "Synchronous cleanup reaps an owned real-home child",
        .enabled(if: ProcessInfo.processInfo.environment["VIGIL_LIVE_QUIT"] == "1")
    )
    func liveTerminationCleanup() async throws {
        let probe = CodexUsageProbe()
        let task = Task { try await probe.read(account: .codex2) }
        let pid = try #require(await ownedCodexChild())
        let started = ContinuousClock().now
        probe.stopForTermination()
        let elapsed = started.duration(to: ContinuousClock().now)
        _ = try? await task.value
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(elapsed < .seconds(2))
        print("LIVE_QUIT pid=\(pid) reaped=true elapsed=\(elapsed)")
    }

    private func identity(_ snapshot: CodexUsageSnapshot) -> String? {
        CodexUsageRow.identity(of: snapshot)
    }

    private func format(_ window: UsageWindow?) -> String {
        guard let window else { return "unavailable" }
        let reset = window.resetsAt?.ISO8601Format() ?? "unknown"
        return "\(window.usedPercent)%@\(window.durationMinutes)m/reset=\(reset)"
    }

    private func ownedCodexChild() async -> pid_t? {
        for _ in 0..<100 {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            process.arguments = ["-P", String(getpid())]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let pids = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
            for pid in pids where processPath(pid).hasSuffix("/codex") && getpgid(pid) == pid {
                return pid
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private func processPath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4_096)
        let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard count > 0 else { return "unavailable" }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
