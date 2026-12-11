import AppKit
import Foundation
import Testing
@testable import Vigil

@MainActor
@Suite("History write batching")
struct HistoryBatchingTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-batch-\(UUID().uuidString)")
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let key = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)

    func window(_ used: Double, offset: TimeInterval = 0) -> UsageWindow {
        UsageWindow(durationMinutes: 300, usedPercent: used, resetsAt: date.addingTimeInterval(7_200), observedAt: date.addingTimeInterval(offset))
    }

    @Test("Readings coalesce into a trailing write and reload with private permissions")
    func trailingWrite() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = UsageHistory(directory: directory, now: { date })
        let url = directory.appendingPathComponent("quota-history.json")
        let quota = QuotaHistory(fileURL: url, now: { date }, usage: usage, writeInterval: 0.15)
        quota.record(window(1), for: key)
        quota.record(window(2, offset: 60), for: key)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: usage.rawURL.path))
        try await Task.sleep(for: .milliseconds(300))
        let inode = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
        try await Task.sleep(for: .milliseconds(300))
        #expect(try (FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber) == inode)
        #expect(QuotaHistory(fileURL: url, now: { date }).samples(for: key).map(\.used) == [1, 2])
        #expect(UsageHistory(directory: directory, now: { date }).observations(for: key).map(\.used) == [1, 2])
        for path in [url.path, usage.rawURL.path] {
            #expect(try (FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        }
        #expect(try (FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    }

    @Test("Termination flushes pending readings")
    func termination() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = UsageHistory(directory: directory, now: { date })
        let url = directory.appendingPathComponent("quota-history.json")
        let quota = QuotaHistory(fileURL: url, now: { date }, usage: usage, writeInterval: 60)
        let delegate = AppDelegate(store: ThreadStore(), usageStore: CodexUsageStore(history: quota))
        quota.record(window(1), for: key)
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(QuotaHistory(fileURL: url, now: { date }).samples(for: key).count == 1)
        #expect(UsageHistory(directory: directory, now: { date }).observations(for: key).count == 1)
    }

    @Test("Deletion and disabling persist immediately without resurrecting history")
    func deleteAndDisable() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = UsageHistory(directory: directory, now: { date })
        let quota = QuotaHistory(fileURL: directory.appendingPathComponent("quota-history.json"), now: { date }, usage: usage, writeInterval: 0.15)
        quota.record(window(1), for: key)
        usage.isEnabled = false
        #expect(UsageHistory(directory: directory, now: { date }).observations(for: key).count == 1)
        usage.deleteAll()
        #expect(!FileManager.default.fileExists(atPath: usage.rawURL.path))
        try await Task.sleep(for: .milliseconds(300))
        #expect(!FileManager.default.fileExists(atPath: usage.rawURL.path))
    }

    @Test("Clears and identity replacement persist immediately and cancel stale writes")
    func clears() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = UsageHistory(directory: directory, now: { date })
        let url = directory.appendingPathComponent("quota-history.json")
        let quota = QuotaHistory(fileURL: url, now: { date }, usage: usage, writeInterval: 0.15)
        for provider in ["antigravity", "devin"] {
            let other = QuotaKey(provider: provider, slot: provider, durationMinutes: 300)
            quota.record(window(1), for: other)
            if provider == "devin" { quota.clearDevin() } else { quota.clearAntigravity() }
            #expect(QuotaHistory(fileURL: url, now: { date }).samples(for: other).isEmpty)
            #expect(UsageHistory(directory: directory, now: { date }).observations(for: other).isEmpty)
        }
        quota.record(window(1), for: key)
        let replacement = CodexUsageSnapshot(limitID: "codex", fiveHour: window(2, offset: 60), weekly: nil, receivedAt: date.addingTimeInterval(60))
        quota.record(replacement, slot: .codex, replacingIdentity: true)
        #expect(QuotaHistory(fileURL: url, now: { date }).samples(for: key).map(\.used) == [2])
        #expect(UsageHistory(directory: directory, now: { date }).observations(for: key).map(\.used) == [2])
        try await Task.sleep(for: .milliseconds(300))
        #expect(QuotaHistory(fileURL: url, now: { date }).samples(for: key).map(\.used) == [2])
    }
}
