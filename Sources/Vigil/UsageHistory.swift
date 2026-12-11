import Foundation
import os

private let historyLog = Logger(subsystem: "com.leon.vigil", category: "usage-history")

/// LH1: long local usage history; LF1 forecasts read it. `QuotaHistory` feeds it only fresh,
/// successful readings with its own segmentation; this type adds the stale/duplicate guards,
/// retention and aggregates.
///
/// Raw observations live in `usage-history.json` (13–14 days). Older ones are folded into bins in
/// `usage-summaries.json` (26 weeks), and completed days into `usage-daily.json` (730 days).
/// Recent bins and all segment summaries are derived on demand.
@MainActor
public final class UsageHistory {
    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Vigil")
    }

    static let rawRetention = 14 * 86_400
    /// Folding keeps this much raw, aligned to the hour, so folding runs about once a day.
    static let foldKeep = 13 * 86_400
    static let summaryRetention = 182 * 86_400
    static let maxStreams = 24
    /// At the cap, a new stream replaces the least recently active one idle at least this long.
    static let evictAfterIdle = 30 * 86_400
    static let maxObservations = 20_160
    static let maxBins = 20_000
    static let minSpacing = 60
    static let maxAge: TimeInterval = 600
    static let maxAhead: TimeInterval = 300

    /// How a reading relates to the previous one of its stream, as `QuotaHistory` classified it.
    enum Boundary: Int, Codable, Sendable {
        case continued = 0
        /// Continuity unknown: first reading, or the previous one could not be compared.
        case start = 1
        /// A new reset window began.
        case reset = 2
        /// Unexpected reset change or usage drop; continuity ended.
        case broken = 3
    }

    struct Observation: Equatable, Codable {
        let at: Int
        let used: Double
        let resetsAt: Int?
        let offsetMinutes: Int
        let segment: Int
        let boundary: Boundary

        init(at: Int, used: Double, resetsAt: Int?, offsetMinutes: Int, segment: Int, boundary: Boundary) {
            self.at = at; self.used = used; self.resetsAt = resetsAt
            self.offsetMinutes = offsetMinutes; self.segment = segment; self.boundary = boundary
        }

        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            at = try c.decode(Int.self)
            used = try c.decode(Double.self)
            resetsAt = try c.decodeNil() ? nil : try c.decode(Int.self)
            offsetMinutes = try c.decode(Int.self)
            segment = try c.decode(Int.self)
            boundary = try c.decode(Boundary.self)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(at); try c.encode(used)
            if let resetsAt { try c.encode(resetsAt) } else { try c.encodeNil() }
            try c.encode(offsetMinutes); try c.encode(segment); try c.encode(boundary)
        }
    }

    struct Flags: OptionSet, Codable, Equatable {
        let rawValue: Int
        static let start = Flags(rawValue: 1)
        static let reset = Flags(rawValue: 2)
        static let broken = Flags(rawValue: 4)
        /// Some reading in the bin was at or above 100%.
        static let capped = Flags(rawValue: 8)
    }

    /// One stream's readings within a bin of one segment. An interval between two readings of the
    /// same segment belongs whole to the bin of its later reading; `deltaFrom` says where the
    /// earliest such interval began, which may be before `start`.
    struct Bin: Equatable, Codable {
        var start: Int
        var segment: Int
        var count = 0
        var firstAt: Int
        var firstUsed: Double
        var lastAt: Int
        var lastUsed: Double
        var resetsAt: Int?
        var deltaFrom: Int?
        /// Signed sum of used-% changes over valid intervals; endpoints, never redistributed.
        var delta: Double = 0
        /// Seconds of valid (same-segment) intervals ending in this bin.
        var covered = 0
        var largestGap = 0
        var flags: Flags = []
        var offsetMinutes: Int

        init(start: Int, first: Observation) {
            self.start = start; segment = first.segment
            firstAt = first.at; firstUsed = first.used; lastAt = first.at; lastUsed = first.used
            resetsAt = first.resetsAt; offsetMinutes = first.offsetMinutes
        }

        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            func optional() throws -> Int? { try c.decodeNil() ? nil : try c.decode(Int.self) }
            start = try c.decode(Int.self); segment = try c.decode(Int.self); count = try c.decode(Int.self)
            firstAt = try c.decode(Int.self); firstUsed = try c.decode(Double.self)
            lastAt = try c.decode(Int.self); lastUsed = try c.decode(Double.self)
            resetsAt = try optional(); deltaFrom = try optional()
            delta = try c.decode(Double.self); covered = try c.decode(Int.self); largestGap = try c.decode(Int.self)
            flags = Flags(rawValue: try c.decode(Int.self)); offsetMinutes = try c.decode(Int.self)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            func optional(_ value: Int?) throws { if let value { try c.encode(value) } else { try c.encodeNil() } }
            try c.encode(start); try c.encode(segment); try c.encode(count)
            try c.encode(firstAt); try c.encode(firstUsed); try c.encode(lastAt); try c.encode(lastUsed)
            try optional(resetsAt); try optional(deltaFrom)
            try c.encode(delta); try c.encode(covered); try c.encode(largestGap)
            try c.encode(flags.rawValue); try c.encode(offsetMinutes)
        }
    }

    struct Segment: Equatable {
        let id: Int
        /// How it began; `.continued` means it began before the retained history.
        let began: Boundary
        let startAt: Int
        let endAt: Int
        let firstUsed: Double
        let lastUsed: Double
        let resetsAt: Int?
        let count: Int
        let delta: Double
        let covered: Int
        let largestGap: Int
        let capped: Bool
    }

    private struct Point { let at: Int; let used: Double; let segment: Int }
    private struct Stream<Item: Codable>: Codable { let k: QuotaKey; var o: [Item] }
    private struct File<Item: Codable>: Codable { var v = 1; var streams: [Stream<Item>] }

    let rawURL: URL
    let summaryURL: URL
    let dailyURL: URL
    private let now: @Sendable () -> Date
    /// Follows the system zone, so readings after travel record the new local offset.
    let timeZone: TimeZone
    /// Off stops collecting; nothing is deleted.
    public var isEnabled = true {
        didSet { if !isEnabled && oldValue { commit() } }
    }
    private var raw: [QuotaKey: [Observation]] = [:]
    private var stored: [QuotaKey: [Bin]] = [:]
    private var daily: [QuotaKey: [UsageDailyRow]] = [:]
    private var rawDirty = false
    private var storedDirty = false
    private var dailyDirty = false
    private var foldedDay: Int?
    /// Bumped by deletion and account replacement; derived forecasts from an older one are void.
    private(set) var generation = 0
    /// Streams with readings added since the last `takeChanged()`.
    private var changed: Set<QuotaKey> = []
    /// Streams refused at the cap this launch, so each is logged once.
    private var refused: Set<QuotaKey> = []

    public init(directory: URL, now: @escaping @Sendable () -> Date = Date.init, timeZone: TimeZone = .autoupdatingCurrent) {
        rawURL = directory.appendingPathComponent("usage-history.json")
        summaryURL = directory.appendingPathComponent("usage-summaries.json")
        dailyURL = directory.appendingPathComponent("usage-daily.json")
        self.now = now
        self.timeZone = timeZone
        // A missing or unreadable file starts empty; a corrupt one is rewritten valid below.
        (raw, rawDirty) = Self.load(rawURL)
        (stored, storedDirty) = Self.load(summaryURL)
        (daily, dailyDirty) = Self.load(dailyURL)
        commit()
    }

    func observations(for key: QuotaKey) -> [Observation] { raw[key] ?? [] }

    /// Stored (folded) bins followed by bins computed from the raw observations.
    func bins(for key: QuotaKey) -> [Bin] {
        let old = stored[key] ?? []
        return old + Self.makeBins(raw[key] ?? [], previous: old.last.map(Self.point), size: Self.binSize(key))
    }

    func segments(for key: QuotaKey) -> [Segment] { Self.segments(bins(for: key)) }

    func dailyRows(for key: QuotaKey) -> [UsageDailyRow] { daily[key] ?? [] }

    var keys: Set<QuotaKey> { streamKeys }

    func takeChanged() -> Set<QuotaKey> {
        defer { changed = [] }
        return changed
    }

    static func binSize(_ key: QuotaKey) -> Int { key.durationMinutes <= 300 ? 900 : 3_600 }

    /// Adds one accepted reading. Call `commit()` after a reply's windows are added.
    func add(_ window: UsageWindow, for key: QuotaKey, boundary: Boundary) {
        guard isEnabled else { return }
        let date = now()
        let observed = window.observedAt.timeIntervalSince1970
        guard observed.isFinite, window.usedPercent.isFinite, window.usedPercent >= 0,
              window.observedAt >= date.addingTimeInterval(-Self.maxAge),
              window.observedAt <= date.addingTimeInterval(Self.maxAhead) else { return }
        let reset = window.resetsAt.map(\.timeIntervalSince1970)
        if let reset, !reset.isFinite { return }
        guard streamKeys.contains(key) || streamKeys.count < Self.maxStreams || evictIdleStream(now: date) else {
            if refused.insert(key).inserted {
                historyLog.notice("stream cap reached: not recording \(key.provider, privacy: .public)/\(key.slot, privacy: .public)/\(key.durationMinutes, privacy: .public)/\(key.modelID ?? "-", privacy: .public)")
            }
            return
        }
        let at = Int(observed.rounded(.down))
        let previous = raw[key]?.last.map(Self.point) ?? stored[key]?.last.map(Self.point)
        if let previous, at <= previous.at { return }
        var kind = boundary
        if previous == nil, kind == .continued { kind = .start }
        if kind == .continued, let previous, at - previous.at < Self.minSpacing { return }
        let segment = kind == .continued ? previous?.segment ?? at : at
        let observation = Observation(
            at: at, used: window.usedPercent, resetsAt: reset.map { Int($0.rounded(.down)) },
            offsetMinutes: timeZone.secondsFromGMT(for: window.observedAt) / 60, segment: segment, boundary: kind
        )
        var list = raw[key] ?? []
        list.append(observation)
        if list.count > Self.maxObservations { list.removeFirst(list.count - Self.maxObservations) }
        raw[key] = list
        rawDirty = true
        changed.insert(key)
    }

    func prepare() {
        if isEnabled { foldDays() }
        prune()
    }

    /// Folds completed days once a day, prunes, and writes whichever file changed.
    func commit() {
        prepare()
        if rawDirty { rawDirty = !Self.write(raw, to: rawURL) }
        if storedDirty { storedDirty = !Self.write(stored, to: summaryURL) }
        if dailyDirty { dailyDirty = !Self.write(daily, to: dailyURL) }
    }

    /// Recomputes day rows the bins still cover; idempotent, so restarts never add a day twice.
    private func foldDays() {
        let date = now()
        let today = UsageDailyRollup.day(Int(date.timeIntervalSince1970.rounded(.down)), offsetMinutes: timeZone.secondsFromGMT(for: date) / 60)
        guard foldedDay != today else { return }
        foldedDay = today
        for key in streamKeys {
            let old = daily[key] ?? []
            let rows = UsageDailyRollup.merge(old, bins: bins(for: key), key: key, today: today)
            guard rows != old else { continue }
            daily[key] = rows.isEmpty ? nil : rows
            dailyDirty = true
        }
    }

    /// Account replacement: that slot's history belongs to another login.
    func clear(provider: String, slot: String) {
        let match: (QuotaKey) -> Bool = { $0.provider == provider && $0.slot == slot }
        if raw.keys.contains(where: match) { raw = raw.filter { !match($0.key) }; rawDirty = true }
        if stored.keys.contains(where: match) { stored = stored.filter { !match($0.key) }; storedDirty = true }
        if daily.keys.contains(where: match) { daily = daily.filter { !match($0.key) }; dailyDirty = true }
        generation += 1
    }

    /// Settings › Delete History: removes raw data, aggregates and daily rows.
    public func deleteAll() {
        raw = [:]; stored = [:]; daily = [:]
        rawDirty = false; storedDirty = false; dailyDirty = false
        changed = []
        generation += 1
        for url in [rawURL, summaryURL, dailyURL] { try? FileManager.default.removeItem(at: url) }
    }

    private var streamKeys: Set<QuotaKey> { Set(raw.keys).union(stored.keys).union(daily.keys) }

    /// Newest reading, bin or end of a local day with a row, in epoch seconds.
    private func lastActivity(_ key: QuotaKey) -> TimeInterval {
        let rows = daily[key]?.map { (Double($0.day) + 1) * 86_400 - Double($0.offsetMinutes) * 60 }.max()
        return [raw[key]?.last.map { Double($0.at) }, stored[key]?.last.map { Double($0.lastAt) }, rows].compactMap { $0 }.max() ?? -.infinity
    }

    /// Removes the least recently active stream if it has been idle for `evictAfterIdle`.
    private func evictIdleStream(now date: Date) -> Bool {
        let oldest = streamKeys.map { (lastActivity($0), $0) }.min {
            ($0.0, $0.1.provider, $0.1.slot, $0.1.durationMinutes, $0.1.modelID ?? "")
                < ($1.0, $1.1.provider, $1.1.slot, $1.1.durationMinutes, $1.1.modelID ?? "")
        }
        guard let (last, key) = oldest, last <= date.timeIntervalSince1970 - Double(Self.evictAfterIdle) else { return false }
        if raw.removeValue(forKey: key) != nil { rawDirty = true }
        if stored.removeValue(forKey: key) != nil { storedDirty = true }
        if daily.removeValue(forKey: key) != nil { dailyDirty = true }
        changed.remove(key)
        generation += 1
        return true
    }

    private func prune() {
        let date = Int(now().timeIntervalSince1970.rounded(.down))
        for (key, list) in raw {
            guard let first = list.first, first.at < date - Self.rawRetention else { continue }
            let foldBefore = Self.align(date - Self.foldKeep, 3_600)
            let split = list.firstIndex { $0.at >= foldBefore } ?? list.count
            let old = stored[key] ?? []
            stored[key] = old + Self.makeBins(Array(list[..<split]), previous: old.last.map(Self.point), size: Self.binSize(key))
            raw[key] = split == list.count ? nil : Array(list[split...])
            rawDirty = true; storedDirty = true
        }
        let cutoff = date - Self.summaryRetention
        for (key, bins) in stored {
            var kept = bins.filter { $0.start + Self.binSize(key) > cutoff }
            if kept.count > Self.maxBins { kept.removeFirst(kept.count - Self.maxBins) }
            guard kept.count != bins.count else { continue }
            stored[key] = kept.isEmpty ? nil : kept
            storedDirty = true
        }
    }

    nonisolated static func align(_ time: Int, _ size: Int) -> Int { time - ((time % size) + size) % size }

    private nonisolated static func point(_ observation: Observation) -> Point {
        Point(at: observation.at, used: observation.used, segment: observation.segment)
    }

    private static func point(_ bin: Bin) -> Point { Point(at: bin.lastAt, used: bin.lastUsed, segment: bin.segment) }

    /// Bins for a chronological run of observations with no earlier history.
    nonisolated static func bins(from observations: [Observation], size: Int) -> [Bin] { makeBins(observations, previous: nil, size: size) }

    private nonisolated static func makeBins(_ observations: [Observation], previous: Point?, size: Int) -> [Bin] {
        var bins: [Bin] = []
        var previous = previous
        for observation in observations {
            let start = align(observation.at, size)
            if bins.last.map({ $0.start != start || $0.segment != observation.segment }) ?? true {
                bins.append(Bin(start: start, first: observation))
            }
            var bin = bins.removeLast()
            bin.count += 1
            bin.lastAt = observation.at
            bin.lastUsed = observation.used
            bin.resetsAt = observation.resetsAt
            switch observation.boundary {
            case .continued: break
            case .start: bin.flags.insert(.start)
            case .reset: bin.flags.insert(.reset)
            case .broken: bin.flags.insert(.broken)
            }
            if observation.used >= 100 { bin.flags.insert(.capped) }
            if let previous, previous.segment == observation.segment {
                let gap = observation.at - previous.at
                bin.delta += observation.used - previous.used
                bin.covered += gap
                bin.largestGap = max(bin.largestGap, gap)
                bin.deltaFrom = min(bin.deltaFrom ?? previous.at, previous.at)
            }
            bins.append(bin)
            previous = point(observation)
        }
        return bins
    }

    private static func segments(_ bins: [Bin]) -> [Segment] {
        var result: [Segment] = []
        var index = bins.startIndex
        while index < bins.endIndex {
            let id = bins[index].segment
            let end = bins[index...].firstIndex { $0.segment != id } ?? bins.endIndex
            let group = bins[index..<end]
            let first = group.first!, last = group.last!
            let began: Boundary = first.flags.contains(.reset) ? .reset
                : first.flags.contains(.broken) ? .broken
                : first.flags.contains(.start) ? .start : .continued
            result.append(Segment(
                id: id, began: began, startAt: first.firstAt, endAt: last.lastAt,
                firstUsed: first.firstUsed, lastUsed: last.lastUsed, resetsAt: last.resetsAt,
                count: group.reduce(0) { $0 + $1.count }, delta: group.reduce(0) { $0 + $1.delta },
                covered: group.reduce(0) { $0 + $1.covered }, largestGap: group.map(\.largestGap).max() ?? 0,
                capped: group.contains { $0.flags.contains(.capped) }
            ))
            index = end
        }
        return result
    }

    private static func load<Item: Codable>(_ url: URL) -> ([QuotaKey: [Item]], dirty: Bool) {
        guard let data = try? Data(contentsOf: url) else { return ([:], false) }
        guard let file = try? JSONDecoder().decode(File<Item>.self, from: data), file.v == 1 else { return ([:], true) }
        var result: [QuotaKey: [Item]] = [:]
        for stream in file.streams where !stream.o.isEmpty { result[stream.k, default: []] += stream.o }
        return (result, false)
    }

    private static func write<Item: Codable>(_ streams: [QuotaKey: [Item]], to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let file = File(streams: streams.map { Stream(k: $0.key, o: $0.value) })
            try JSONEncoder().encode(file).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            // History is disposable; a failed write never fails an accepted refresh.
            return false
        }
    }
}
