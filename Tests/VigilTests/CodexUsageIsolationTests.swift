import Foundation
import Testing
@testable import Vigil

@Suite("Codex usage home isolation")
struct CodexUsageIsolationTests {
    @Test("Account slots targeting the same canonical home share one probe lock")
    func sameHomeSharesLock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-codex-isolation-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("home/.codex"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-codex")
        try #"""
        #!/bin/sh
        IFS= read -r line
        printf '{"id":1,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
        IFS= read -r line
        IFS= read -r line
        printf '%s\n' '{"id":2,"result":{"account":null}}'
        """#.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var configuration = CodexProbeConfiguration(
            executableURL: executable, userHome: root.appendingPathComponent("home"),
            lockDirectory: root.appendingPathComponent("locks"), temporaryRoot: root.appendingPathComponent("tmp"),
            deadline: 5, exitGrace: 0, termGrace: 0.05)
        configuration.codex2Home.url = root.appendingPathComponent("home/.codex")
        let locked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        var firstConfiguration = configuration
        firstConfiguration.beforeSpawn = { locked.signal(); release.wait() }
        let first = CodexUsageProbe(configuration: firstConfiguration)
        let task = Task { try await first.read(account: .codex) }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { locked.wait(); continuation.resume() }
        }
        let second = CodexUsageProbe(configuration: configuration)
        await #expect(throws: CodexUsageError.busy) { try await second.read(account: .codex2) }
        release.signal()
        _ = try? await task.value
    }
}

extension CodexUsageIsolationTests {
    @Test("Read failures stay bounded with disposable children", arguments: ["malformed", "partial", "exit", "hang", "stderr"])
    func readFailureModes(_ mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-codex-read-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("home/.codex"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-codex")
        let ending: String
        switch mode {
        case "malformed": ending = "printf '%s\\n' '{broken'"
        case "partial": ending = "printf '%s' '{\"id\":1'"
        case "exit": ending = "exit 7"
        case "stderr": ending = "printf '%s\\n' 'diagnostic noise' >&2\nprintf '%s\\n' '{\"id\":1,\"result\":{\"codexHome\":\"wrong\"}}'"
        default: ending = "IFS= read -r line"
        }
        try ("#!/bin/sh\nIFS= read -r line\n" + ending + "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let probe = CodexUsageProbe(configuration: CodexProbeConfiguration(
            executableURL: executable, userHome: root.appendingPathComponent("home"),
            lockDirectory: root.appendingPathComponent("locks"), temporaryRoot: root.appendingPathComponent("tmp"),
            deadline: mode == "hang" ? 1 : 5, exitGrace: 0, termGrace: 0.05))
        do {
            _ = try await probe.read(account: .codex)
            Issue.record("Expected read failure for \(mode)")
        } catch {
            switch mode {
            case "hang": #expect(error as? CodexUsageError == .timedOut)
            case "partial", "exit": #expect(error as? CodexUsageError == .childExited)
            case "stderr": #expect(error as? CodexUsageError == .wrongHome)
            default: break // Malformed JSON may preserve Foundation's decoding error.
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("tmp").path).isEmpty)
    }
}
