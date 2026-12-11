import Foundation

/// A short, identity-free cache. Only AppDelegate's production composition chooses the real path.
@MainActor
public final class QuotaHistory {
    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vigil/quota-history.json")
    }

    struct Sample: Codable, Equatable {
        let used: Double
        let observedAt: Date
        let resetsAt: Date?
        let segment: UInt64
    }

    private struct Entry: Codable {
        let key: QuotaKey
        var samples: [Sample] = []
        var segment: UInt64 = 0
        var resetMarker: Date?
        var invalidation: QuotaPace.Invalidation?
    }

    private let fileURL: URL
    private let now: @Sendable () -> Date
    private var entries: [QuotaKey: Entry] = [:]
    private let writeInterval: TimeInterval
    private var pendingWrite: Task<Void, Never>?
    /// LH1: long history, fed every accepted usable reading with this type's segmentation.
    let usage: UsageHistory?
    /// LF1: learned forecasts over `usage`, refreshed after each accepted batch.
    let forecaster: QuotaForecaster?

    init(fileURL: URL, now: @escaping @Sendable () -> Date = Date.init, usage: UsageHistory? = nil, forecaster: QuotaForecaster? = nil, writeInterval: TimeInterval = 0) {
        self.writeInterval = writeInterval
        self.fileURL = fileURL
        self.now = now
        self.usage = usage
        self.forecaster = forecaster
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            for entry in saved { entries[entry.key] = entry }
        }
        prune(at: now())
        if FileManager.default.fileExists(atPath: fileURL.path) { persist() }
    }

    func samples(for key: QuotaKey) -> [Sample] { entries[key]?.samples ?? [] }

    func evidence(for key: QuotaKey, window: UsageWindow) -> QuotaPace.Evidence {
        guard let entry = entries[key] else { return .init() }
        let recent: [QuotaPace.Measurement]
        if let last = entry.samples.last, last.observedAt == window.observedAt,
           last.used == window.usedPercent, last.resetsAt == window.resetsAt,
           Self.usable(window) {
            let cutoff = window.observedAt.addingTimeInterval(-QuotaPace.horizon(minutes: window.durationMinutes))
            recent = entry.samples.filter {
                $0.segment == last.segment && $0.observedAt >= cutoff && $0.observedAt <= window.observedAt
            }.map { .init(used: $0.used, at: $0.observedAt) }
        } else {
            recent = []
        }
        return .init(invalidation: entry.invalidation, recent: recent)
    }

    func record(_ window: UsageWindow, for key: QuotaKey) {
        prune(at: now())
        append(window, for: key)
        scheduleWrite()
        forecaster?.update()
    }

    func record(_ snapshot: CodexUsageSnapshot, slot: CodexAccountID, replacingIdentity: Bool) {
        prune(at: now())
        if replacingIdentity {
            clear(provider: "codex", slot: slot.rawValue)
            usage?.clear(provider: "codex", slot: slot.rawValue)
        }
        for window in [snapshot.fiveHour, snapshot.weekly].compactMap({ $0 }) where window.observedAt == snapshot.receivedAt {
            append(window, for: QuotaKey(provider: "codex", slot: slot.rawValue, durationMinutes: window.durationMinutes))
        }
        if replacingIdentity { flush() } else { scheduleWrite() }
        forecaster?.update()
    }

    func record(_ reading: ClaudeUsageReading, slot account: ClaudeAccountID = .claude, replacingIdentity: Bool) {
        let slot = account.rawValue
        prune(at: now())
        if replacingIdentity {
            clear(provider: "claude", slot: slot)
            usage?.clear(provider: "claude", slot: slot)
        }
        for report in [reading.fiveHour, reading.weekly] {
            if case .value(let window) = report, window.observedAt == reading.receivedAt {
                append(window, for: QuotaKey(provider: "claude", slot: slot, durationMinutes: window.durationMinutes))
            }
        }
        if let models = reading.modelScoped {
            for model in models where model.window.observedAt == reading.receivedAt {
                append(model.window, for: QuotaKey(provider: "claude", slot: slot, durationMinutes: model.window.durationMinutes, modelID: model.id))
            }
        } else {
            for (id, legacy) in reading.legacyModels {
                if case .value(let window) = legacy.report, window.observedAt == reading.receivedAt {
                    append(window, for: QuotaKey(provider: "claude", slot: slot, durationMinutes: window.durationMinutes, modelID: id))
                }
            }
        }
        if replacingIdentity { flush() } else { scheduleWrite() }
        forecaster?.update()
    }

    func record(_ reading: AntigravityUsageReading) {
        prune(at: now())
        for bucket in reading.buckets {
            if let window = bucket.window, window.observedAt == reading.receivedAt { append(window, for: bucket.key) }
        }
        scheduleWrite()
        forecaster?.update()
    }

    func clearAntigravity() {
        clear(provider: "antigravity", slot: "antigravity")
        usage?.clear(provider: "antigravity", slot: "antigravity")
        flush()
        forecaster?.clear(provider: "antigravity", slot: "antigravity")
    }

    func clearDevin() {
        clear(provider: "devin", slot: "devin")
        usage?.clear(provider: "devin", slot: "devin")
        flush()
        forecaster?.clear(provider: "devin", slot: "devin")
    }

    private func clear(provider: String, slot: String) {
        entries = entries.filter { $0.key.provider != provider || $0.key.slot != slot }
    }

    private static func usable(_ window: UsageWindow) -> Bool {
        guard window.durationMinutes > 0, let reset = window.resetsAt,
              reset.timeIntervalSince1970.isFinite else { return false }
        let left = reset.timeIntervalSince(window.observedAt)
        return left > 0 && left <= Double(window.durationMinutes) * 60
    }

    /// Accepted readings also go to `usage`, with how they continue the previous one.
    private func append(_ window: UsageWindow, for key: QuotaKey) {
        guard window.observedAt.timeIntervalSince1970.isFinite,
              window.usedPercent.isFinite, window.usedPercent >= 0,
              window.observedAt >= now().addingTimeInterval(-172_800) else { return }
        var entry = entries[key] ?? Entry(key: key)
        let previous = entry.samples.last
        // Duplicate and out-of-order replies never replace the latest observation.
        if let previous, window.observedAt <= previous.observedAt { return }
        let usable = Self.usable(window)
        let previousWindow = previous.map {
            UsageWindow(durationMinutes: key.durationMinutes, usedPercent: $0.used, resetsAt: $0.resetsAt, observedAt: $0.observedAt)
        }
        let previousUsable = previousWindow.map(Self.usable) ?? false
        // Not-started readings slide their reset with each observation; that is not a real jump.
        let sliding = window.isNotStarted && previousWindow?.isNotStarted == true
        // First use after a not-started reading starts a new window, if its reset says the window
        // began since that reading (2 min tolerance); an earlier start is still a real jump.
        var firstUse = false
        if !window.isNotStarted, let previousWindow, previousWindow.isNotStarted, let reset = window.resetsAt {
            let start = reset.addingTimeInterval(-Double(key.durationMinutes) * 60)
            firstUse = start >= previousWindow.observedAt.addingTimeInterval(-120)
                && start <= window.observedAt.addingTimeInterval(120)
        }
        var boundary = UsageHistory.Boundary.continued
        if usable, let reset = window.resetsAt {
            if let priorReset = entry.resetMarker {
                let shift = reset.timeIntervalSince(priorReset)
                let drop = previous.map { $0.used - window.usedPercent } ?? 0
                let newWindow = firstUse || (window.observedAt >= priorReset && reset > priorReset)
                    || (previousUsable && shift > 600 && drop >= 2)
                if newWindow {
                    entry.segment &+= 1
                    entry.invalidation = nil
                    boundary = .reset
                } else if abs(shift) > 600, !sliding {
                    entry.segment &+= 1
                    entry.invalidation = entry.invalidation ?? .resetChanged
                    boundary = .broken
                } else if previousUsable, drop >= 2 {
                    entry.segment &+= 1
                    entry.invalidation = entry.invalidation ?? .usageDropped
                    boundary = .broken
                } else if previous != nil, !previousUsable {
                    entry.segment &+= 1
                    boundary = .start
                }
            } else if previous != nil {
                entry.segment &+= 1
                boundary = .start
            }
            // Carry the mark through chained jitter, not relative to the first deadline.
            entry.resetMarker = reset
        } else {
            entry.segment &+= 1
        }
        let reset = window.resetsAt.flatMap { $0.timeIntervalSince1970.isFinite ? $0 : nil }
        entry.samples.append(Sample(used: window.usedPercent, observedAt: window.observedAt, resetsAt: reset, segment: entry.segment))
        entries[key] = entry
        // Unusable readings (no or out-of-window reset) are not kept long term.
        if usable { usage?.add(window, for: key, boundary: previous == nil && boundary == .continued ? .start : boundary) }
    }

    private func prune(at date: Date) {
        let cutoff = date.addingTimeInterval(-172_800)
        for key in Array(entries.keys) {
            guard var entry = entries[key] else { continue }
            entry.samples.removeAll { $0.observedAt < cutoff }
            if entry.samples.isEmpty {
                // Keep only invalidation metadata until reset; never retain older raw usage.
                if entry.invalidation == nil || (entry.resetMarker ?? .distantPast) <= date {
                    entries.removeValue(forKey: key)
                    continue
                }
            }
            entries[key] = entry
        }
    }

    private func scheduleWrite() {
        usage?.prepare()
        guard writeInterval > 0 else { flush(); return }
        guard pendingWrite == nil else { return }
        pendingWrite = Task { [weak self, writeInterval] in
            do { try await Task.sleep(for: .seconds(writeInterval)) } catch { return }
            self?.flush()
        }
    }

    func flush() {
        pendingWrite?.cancel()
        pendingWrite = nil
        persist()
        usage?.commit()
    }

    private func persist() {
        prune(at: now())
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(Array(entries.values))
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            // A disposable cache cannot fail an accepted quota refresh.
        }
    }
}
