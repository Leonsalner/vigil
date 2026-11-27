import Foundation
import VigilCLICore

/// The last successful limits per account slot, so a relaunch shows them (dimmed, as cached)
/// until the first probe answers. Identity-free: no email, organization, account id, credit id
/// or credentials. Also keeps the CLI version and the Codex banked-reset count and expiry dates
/// (display only; a cached reset is never actionable). Only AppDelegate's production composition
/// chooses the real path.
@MainActor
public final class LastUsageCache {
    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vigil/last-usage.json")
    }

    struct Window: Codable, Equatable {
        enum Kind: String, Codable { case fiveHour, weekly, model }
        let kind: Kind
        let durationMinutes: Int
        let usedPercent: Double
        let resetsAt: Date?
        let observedAt: Date
        var modelID: String?
        var displayName: String?

        init(_ kind: Kind, _ window: UsageWindow, modelID: String? = nil, displayName: String? = nil) {
            self.kind = kind
            durationMinutes = window.durationMinutes
            usedPercent = window.usedPercent
            resetsAt = window.resetsAt
            observedAt = window.observedAt
            self.modelID = modelID
            self.displayName = displayName
        }

        var usageWindow: UsageWindow {
            UsageWindow(durationMinutes: durationMinutes, usedPercent: usedPercent, resetsAt: resetsAt, observedAt: observedAt)
        }

        var isValid: Bool {
            durationMinutes > 0 && UsageWindow.isValidUsedPercent(usedPercent)
        }

        /// Its reset has passed (or, with no reset time, a full window has elapsed), so the value is spent.
        func isSpent(at now: Date) -> Bool {
            if let resetsAt { return resetsAt <= now }
            return now.timeIntervalSince(observedAt) >= Double(durationMinutes) * 60
        }
    }

    /// The Codex banked-reset ticket: how many, and the reported expiries (nil = none reported).
    struct Resets: Codable, Equatable {
        let count: Int
        let expiries: [Date?]

        init(count: Int, expiries: [Date?]) {
            self.count = count
            self.expiries = expiries
        }

        init(_ resets: BankedResets) {
            self.init(count: resets.count, expiries: resets.available.map(\.expiry))
        }

        /// Expired resets are dropped from the list and from the count.
        func live(at now: Date) -> Resets {
            let kept = expiries.filter { $0.map { $0 > now } ?? true }
            return Resets(count: max(0, count - (expiries.count - kept.count)), expiries: kept)
        }

        var bankedResets: BankedResets {
            BankedResets(count: count, available: expiries.map { BankedReset(expiry: $0) })
        }
    }

    struct Entry: Codable, Equatable {
        let receivedAt: Date
        let windows: [Window]
        /// The CLI version the tooltip shows.
        let version: String?
        let resets: Resets?
        let antigravity: [AntigravityBucket]?

        init(receivedAt: Date, windows: [Window], version: String? = nil, resets: Resets? = nil, antigravity: [AntigravityBucket]? = nil) {
            self.receivedAt = receivedAt
            self.windows = windows
            self.version = version
            self.resets = resets
            self.antigravity = antigravity
        }

        /// Windows still worth showing at `now`; nil when none remain.
        func live(at now: Date) -> Entry? {
            let kept = windows.filter { !$0.isSpent(at: now) }
            let buckets = antigravity?.filter { bucket in
                if let reset = bucket.resetsAt { return reset > now }
                return bucket.window.map { LastUsageCache.Window(.fiveHour, $0).isSpent(at: now) == false } ?? true
            }
            return kept.isEmpty && (buckets?.isEmpty ?? true) ? nil : Entry(receivedAt: receivedAt, windows: kept, version: version, resets: resets?.live(at: now), antigravity: buckets)
        }
    }

    private struct File: Codable {
        static let currentVersion = 1
        var version = currentVersion
        var accounts: [String: Entry]
    }

    private let fileURL: URL
    private var entries: [String: Entry] = [:]

    public init(fileURL: URL) {
        self.fileURL = fileURL
        // A missing, unreadable or unsupported-version file is simply no cache. Windows get the
        // same checks as a fresh reply; an entry left with none is dropped.
        if let data = try? Data(contentsOf: fileURL), let file = try? JSONDecoder().decode(File.self, from: data),
           file.version == File.currentVersion {
            entries = file.accounts.compactMapValues { entry in
                let windows = entry.windows.filter(\.isValid)
                let buckets = entry.antigravity?.filter { AntigravityBucket.validID($0.id) && ($0.usedPercent.map(UsageWindow.isValidUsedPercent) ?? true) }
                guard !windows.isEmpty || buckets?.isEmpty == false else { return nil }
                return Entry(receivedAt: entry.receivedAt, windows: windows, version: entry.version, resets: entry.resets, antigravity: buckets)
            }
        }
    }

    func entry(for slot: String) -> Entry? { entries[slot] }

    func save(_ entry: Entry?, for slot: String) {
        guard entries[slot] != entry else { return }
        entries[slot] = entry
        persist()
    }

    func remove(_ slot: String) { save(nil, for: slot) }

    private func persist() {
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(File(accounts: entries)).write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            // A disposable cache cannot fail an accepted refresh.
        }
    }
}

extension LastUsageCache.Entry {
    init(_ reading: AntigravityUsageReading, visibility: AntigravityVisibility) {
        self.init(receivedAt: reading.receivedAt, windows: [], antigravity: reading.buckets.filter { visibility.includes($0.limitGroup) })
    }

    init?(_ snapshot: CodexUsageSnapshot) {
        let windows = [(Kind.fiveHour, snapshot.fiveHour), (.weekly, snapshot.weekly)].compactMap { kind, window in
            window.map { LastUsageCache.Window(kind, $0) }
        }
        guard !windows.isEmpty else { return nil }
        self.init(receivedAt: snapshot.receivedAt, windows: windows, version: snapshot.codexVersion,
                  resets: snapshot.bankedResets.map(LastUsageCache.Resets.init))
    }

    init?(_ snapshot: ClaudeUsageSnapshot) {
        var windows = [(Kind.fiveHour, snapshot.fiveHour), (.weekly, snapshot.weekly)].compactMap { kind, window in
            window.map { LastUsageCache.Window(kind, $0) }
        }
        windows += snapshot.models.map { LastUsageCache.Window(.model, $0.window, modelID: $0.id, displayName: $0.displayName) }
        guard !windows.isEmpty else { return nil }
        self.init(receivedAt: snapshot.receivedAt, windows: windows, version: snapshot.claudeVersion)
    }

    private typealias Kind = LastUsageCache.Window.Kind

    private func window(_ kind: Kind) -> UsageWindow? { windows.first { $0.kind == kind }?.usageWindow }

    var codexSnapshot: CodexUsageSnapshot {
        CodexUsageSnapshot(limitID: nil, fiveHour: window(.fiveHour), weekly: window(.weekly), receivedAt: receivedAt,
                           codexVersion: version, bankedResets: resets?.bankedResets)
    }

    var claudeSnapshot: ClaudeUsageSnapshot {
        ClaudeUsageSnapshot(
            fiveHour: window(.fiveHour), weekly: window(.weekly),
            models: windows.compactMap { window in
                guard window.kind == .model, let id = window.modelID else { return nil }
                return ClaudeModelWindow(id: id, displayName: window.displayName ?? id, window: window.usageWindow)
            },
            receivedAt: receivedAt, claudeVersion: version
        )
    }
}
