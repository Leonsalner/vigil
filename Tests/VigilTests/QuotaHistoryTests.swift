import Foundation
import Testing
@testable import Vigil

@MainActor
@Suite("Quota history")
struct QuotaHistoryTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let key = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 10_080)

    func file() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("vigil-history-\(UUID())/quota-history.json") }
    func window(_ used: Double, at: TimeInterval = 0, reset: TimeInterval = 302_400, minutes: Int = 10_080) -> UsageWindow {
        UsageWindow(durationMinutes: minutes, usedPercent: used, resetsAt: now.addingTimeInterval(reset), observedAt: now.addingTimeInterval(at))
    }
    func pace(_ history: QuotaHistory, _ w: UsageWindow, key: QuotaKey? = nil) -> QuotaPace {
        QuotaPace(window: w, fresh: true, now: w.observedAt, evidence: history.evidence(for: key ?? self.key, window: w))
    }

    @Test("Unchanged observations, deduplication, out-of-order and isolated slot/model keys")
    func samplesAndKeys() throws {
        let path = file(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let date = now
        let history = QuotaHistory(fileURL: path, now: { date })
        history.record(window(10), for: key)
        history.record(window(10, at: 100), for: key)
        history.record(window(40, at: 100), for: key)
        history.record(window(90, at: 50), for: key)
        #expect(history.samples(for: key).map(\.used) == [10, 10])
        for other in [QuotaKey(provider: "codex", slot: "codex2", durationMinutes: 10_080),
                      QuotaKey(provider: "claude", slot: "claude", durationMinutes: 10_080, modelID: "model")] {
            history.record(window(30), for: other)
            #expect(history.samples(for: other).count == 1)
        }
        let text = try String(contentsOf: path, encoding: .utf8)
        #expect(!text.contains("email") && !text.contains("accountID") && !text.contains("creditId"))
        let mode = try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test("Measured weekly burst, downtime average and exact horizon cutoff")
    func recentRate() {
        let path = file(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let date = now
        let h = QuotaHistory(fileURL: path, now: { date })
        h.record(window(0, at: -86_401), for: key)
        h.record(window(5, at: -86_400), for: key)
        let current = window(30)
        h.record(current, for: key)
        let result = pace(h, current)
        #expect(result.recentSpan == 86_400 && result.recentIncrease == 25)
        if case .runsOut(let lead) = result.recent { #expect(abs(lead / 3_600 - 16.8) < 0.001) }
        else { Issue.record("Missing recent projection") }
        #expect(result.average == .lasts(remaining: 40))
    }

    @Test("Sliding not-started readings keep one segment and no invalidation; a real jump still flags")
    func slidingNotStarted() {
        let path = file(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let date = now
        let h = QuotaHistory(fileURL: path, now: { date })
        let fiveHour = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)
        // Each reading reports observedAt + the full window, 15 minutes apart.
        func idle(_ at: TimeInterval, used: Double = 0, reset: TimeInterval? = nil) -> UsageWindow {
            window(used, at: at, reset: reset ?? at + 18_000, minutes: 300)
        }
        h.record(idle(0), for: fiveHour)
        h.record(idle(900), for: fiveHour)
        h.record(idle(1_800), for: fiveHour)
        #expect(Set(h.samples(for: fiveHour).map(\.segment)).count == 1)
        #expect(h.evidence(for: fiveHour, window: idle(1_800)).invalidation == nil)
        h.record(idle(2_700, used: 3, reset: 2_700 + 9_000), for: fiveHour)
        #expect(h.evidence(for: fiveHour, window: idle(2_700, used: 3, reset: 11_700)).invalidation == .resetChanged)
    }

    @Test("Two-point drop invalidates, smaller dip keeps continuity, and chained jitter survives restart")
    func dropsAndJitter() {
        let path = file(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let date = now
        let h = QuotaHistory(fileURL: path, now: { date })
        h.record(window(50, at: -400), for: key)
        h.record(window(49, at: -300, reset: 302_760), for: key)
        #expect(h.evidence(for: key, window: window(49, at: -300, reset: 302_760)).invalidation == nil)
        h.record(window(47, at: -200, reset: 303_120), for: key)
        h.record(window(48, at: -100, reset: 303_480), for: key)
        let w = window(49, reset: 303_840)
        h.record(w, for: key)
        let restarted = QuotaHistory(fileURL: path, now: { date })
        #expect(pace(restarted, w).average == .invalidated(.usageDropped))
        #expect(restarted.samples(for: key).suffix(3).allSatisfy { $0.segment == restarted.samples(for: key).last?.segment })
    }

    @Test("Inclusive ten-minute jitter and unexpected shifts in either direction")
    func shifts() {
        for shift in [-601.0, -600, 600, 601] {
            let path = file(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
            let date = now
            let h = QuotaHistory(fileURL: path, now: { date })
            h.record(window(10, at: -100), for: key)
            let w = window(12, reset: 302_400 + shift)
            h.record(w, for: key)
            #expect(h.evidence(for: key, window: w).invalidation == (abs(shift) > 600 ? .resetChanged : nil))
            #expect(h.samples(for: key).first?.segment == 0)
            #expect(h.samples(for: key).last?.segment == (abs(shift) > 600 ? 1 : 0))
        }
    }

    @Test("Later reset plus drop clears invalidation even before the former deadline")
    func resetWithDrop() {
        let path = file(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let date = now
        let h = QuotaHistory(fileURL: path, now: { date })
        h.record(window(50, at: -200), for: key)
        h.record(window(48, at: -100), for: key)
        let w = window(2, reset: 302_400 + 601)
        h.record(w, for: key)
        #expect(h.evidence(for: key, window: w).invalidation == nil)
        #expect(h.evidence(for: key, window: w).recent.count == 1)
    }

    @Test("Passed previous deadline is a new window even with at most ten-minute shift")
    func passedDeadline() {
        let path = file(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let date = now
        let h = QuotaHistory(fileURL: path, now: { date })
        h.record(window(50, at: -200, reset: -50), for: key)
        h.record(window(48, at: -100, reset: -50), for: key)
        let w = window(49, reset: 500)
        h.record(w, for: key)
        #expect(h.evidence(for: key, window: w).invalidation == nil)
        #expect(h.evidence(for: key, window: w).recent.count == 1)
    }

    @Test("Missing or unusable reset breaks continuity without clearing an invalidation")
    func missingMetadata() {
        let path = file(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let date = now
        let h = QuotaHistory(fileURL: path, now: { date })
        h.record(window(50, at: -300), for: key)
        h.record(window(48, at: -200), for: key)
        h.record(UsageWindow(durationMinutes: 10_080, usedPercent: 49, resetsAt: nil, observedAt: now.addingTimeInterval(-100)), for: key)
        let w = window(50)
        h.record(w, for: key)
        #expect(h.samples(for: key).count == 4)
        #expect(h.evidence(for: key, window: w).recent.count == 1)
        #expect(pace(h, w).average == .invalidated(.usageDropped))
    }

    @Test("Exact 48-hour cutoff, prune on load/write and metadata survives without raw samples")
    func pruning() throws {
        let path = file(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let date = now
        let h = QuotaHistory(fileURL: path, now: { date })
        h.record(window(50, at: -172_800), for: key)
        h.record(window(48, at: -172_799), for: key)
        #expect(h.samples(for: key).count == 2)
        let later = now.addingTimeInterval(2)
        let loaded = QuotaHistory(fileURL: path, now: { later })
        #expect(loaded.samples(for: key).isEmpty)
        #expect(!String(decoding: try Data(contentsOf: path), as: UTF8.self).contains("\"used\""))
        let w = window(49, at: 2)
        loaded.record(w, for: key)
        #expect(pace(loaded, w).average == .invalidated(.usageDropped))
        let mode = try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        let reset = now.addingTimeInterval(302_401)
        let expired = QuotaHistory(fileURL: path, now: { reset })
        #expect(expired.evidence(for: key, window: w).invalidation == nil)
    }

    @Test("Corrupt cache and unwritable path keep in-memory collection usable")
    func persistenceFailure() throws {
        let path = file(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: path)
        let date = now
        let h = QuotaHistory(fileURL: path, now: { date })
        #expect(h.samples(for: key).isEmpty)
        h.record(window(10), for: key)
        #expect(QuotaHistory(fileURL: path, now: { date }).samples(for: key).count == 1)
        // A regular file as the parent is reliably unwritable, including under root test hosts.
        let blocked = QuotaHistory(fileURL: path.appendingPathComponent("child.json"), now: { date })
        blocked.record(window(10), for: key)
        blocked.record(window(12, at: 100), for: key)
        #expect(blocked.samples(for: key).count == 2)
    }
}
