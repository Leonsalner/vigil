import Darwin
import Foundation
import Testing
@testable import Vigil

@Suite("Claude usage live acceptance", .serialized)
struct ClaudeUsageLiveTests {
    @Test(
        "Resolved native binary answers initialize and get_usage in a disposable unauthenticated home",
        .enabled(if: ProcessInfo.processInfo.environment["VIGIL_CLAUDE_UNAUTH_SMOKE"] == "1")
    )
    func unauthenticatedSmoke() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vigil-claude-smoke-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let shapes = ShapeLog()
        var configuration = ClaudeProbeConfiguration(
            lockDirectory: root.appendingPathComponent("locks"),
            temporaryRoot: root.appendingPathComponent("tmp"),
            managedPolicyPaths: ClaudeProbeConfiguration.defaultManagedPolicyPaths(userHome: FileManager.default.homeDirectoryForCurrentUser)
        )
        configuration.disposableHome = home
        configuration.shapeObserver = { shapes.append($0) }
        let resolved = try ClaudeExecutableResolver.resolve(configuration: configuration)
        print("SMOKE executable=\(resolved.executableURL.path) version=\(resolved.version ?? "unknown")")

        let before = listing(root)
        let started = ContinuousClock().now
        let outcome: String
        do {
            let reading = try await ClaudeUsageProbe(configuration: configuration).read()
            outcome = "success fiveHour=\(reading.fiveHour != .absent) weekly=\(reading.weekly != .absent) modelScoped=\(reading.modelScoped?.count ?? -1)"
        } catch {
            outcome = "error \(error)"
        }
        let elapsed = started.duration(to: ContinuousClock().now)
        for shape in shapes.entries { print("SMOKE frame \(shape)") }
        print("SMOKE outcome=\(outcome) elapsed=\(elapsed)")
        let after = listing(root)
        print("SMOKE writes=\(after.subtracting(before).sorted())")
        #expect(listing(root.appendingPathComponent("tmp")).isEmpty)
    }

    @Test(
        "Real Claude config returns plan limits through the production probe",
        .enabled(if: ProcessInfo.processInfo.environment["VIGIL_CLAUDE_LIVE"] == "1")
    )
    func authenticatedRead() async throws {
        let shapes = ShapeLog()
        var configuration = ClaudeProbeConfiguration()
        configuration.shapeObserver = { shapes.append($0) }
        let started = ContinuousClock().now
        do {
            let reading = try await ClaudeUsageProbe(configuration: configuration).read()
            let elapsed = started.duration(to: ContinuousClock().now)
            print("LIVE_CLAUDE version=\(reading.claudeVersion ?? "unknown") elapsed=\(elapsed) provider=\(reading.account.apiProvider ?? "absent") subscription=\(reading.subscriptionType ?? "null") identityPresent=\(reading.account.email != nil)")
            for shape in shapes.entries where shape.hasPrefix("account") { print("LIVE_CLAUDE \(shape)") }
            print("LIVE_CLAUDE fiveHour=\(format(reading.fiveHour)) weekly=\(format(reading.weekly))")
            for model in reading.modelScoped ?? [] {
                print("LIVE_CLAUDE model=\(model.displayName) \(format(.value(model.window)))")
            }
            print("LIVE_CLAUDE modelScopedPresent=\(reading.modelScoped != nil) legacy=\(reading.legacyModels.keys.sorted())")
        } catch {
            for shape in shapes.entries { print("LIVE_CLAUDE frame \(shape)") }
            print("LIVE_CLAUDE error=\(error) elapsed=\(started.duration(to: ContinuousClock().now))")
            throw error
        }
    }

    private func format(_ report: ClaudeReportedWindow) -> String {
        switch report {
        case .absent: "absent"
        case .notReported: "notReported"
        case .value(let window): "\(window.usedPercent)%@\(window.resetsAt?.ISO8601Format() ?? "none")"
        }
    }

    private func listing(_ root: URL) -> Set<String> {
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return [] }
        return Set(enumerator.compactMap { $0 as? String })
    }
}

final class ShapeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ entry: String) { lock.lock(); storage.append(entry); lock.unlock() }
    var entries: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}
