import Foundation

/// Reads the app's CU1 `last-usage.json` read-only, for `vigil limits` while Vigil isn't
/// running. Mirrors the fields `LastUsageCache` writes; nothing else is read.
public enum CachedLimits {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vigil/last-usage.json")
    }

    private struct File: Decodable {
        let version: Int
        let accounts: [String: Entry]
    }

    private struct Entry: Decodable {
        let receivedAt: Date
        let windows: [Window]
    }

    private struct Window: Decodable {
        let kind: String
        let durationMinutes: Int
        let usedPercent: Double
        let resetsAt: Date?
        let observedAt: Date
        let modelID: String?
    }

    /// Every account, marked cached; nil when there is no cache or nothing in it is still live.
    public static func report(cacheURL: URL = defaultURL, now: Date, t3Instances: [String: [String]]?) -> LimitsReport? {
        guard let data = try? Data(contentsOf: cacheURL),
              let file = try? JSONDecoder().decode(File.self, from: data), file.version == 1 else { return nil }
        var anyLive = false
        let accounts = CLIAccounts.all.map { id -> AccountLimits in
            let instances = t3Instances?[id]
            guard let entry = file.accounts[id] else { return AccountLimits(id: id, status: .unknown, t3Instances: instances) }
            let windows = entry.windows.map {
                WindowLimits(kind: $0.kind, model: $0.kind == "model" ? $0.modelID : nil, usedPercent: $0.usedPercent,
                             windowMinutes: $0.durationMinutes, resetsAt: $0.resetsAt, observedAt: $0.observedAt)
            }.filter { !$0.isSpent(at: now) }
            if windows.isEmpty { return AccountLimits(id: id, status: .unknown, t3Instances: instances) }
            anyLive = true
            return AccountLimits(
                id: id, status: .cached, lastSuccess: entry.receivedAt,
                ageSeconds: Int(max(0, now.timeIntervalSince(entry.receivedAt))), t3Instances: instances, windows: windows
            )
        }
        return anyLive ? LimitsReport(vigilRunning: false, generatedAt: now, accounts: accounts) : nil
    }
}
