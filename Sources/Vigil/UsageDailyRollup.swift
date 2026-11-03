import Foundation

/// LH1/LF1 daily tier: one row per identity, local day and recorded offset, kept 730 days.
/// Rows are folded from completed days of LH1 bins; whole intervals belong to their later endpoint.
struct UsageDailyRow: Equatable, Codable, Sendable {
    struct Flags: OptionSet, Equatable, Sendable {
        let rawValue: Int
        static let start = Flags(rawValue: 1)
        static let reset = Flags(rawValue: 2)
        static let broken = Flags(rawValue: 4)
        static let capped = Flags(rawValue: 8)
        /// Some interval crossed the day or an offset change; it teaches no weekday.
        static let ambiguous = Flags(rawValue: 16)
        /// Some interval had a gap above the rhythm threshold.
        static let gap = Flags(rawValue: 32)
    }

    /// Days since 1970-01-01 in the recorded local offset.
    var day: Int
    var offsetMinutes: Int
    /// Signed sum of every same-segment change, eligible or not.
    var observed: Double = 0
    /// Uncapped, unambiguous, non-negative change and its seconds.
    var usable: Double = 0
    var usableExposure = 0
    var exposure = 0
    var largestGap = 0
    var flags: Flags = []

    init(day: Int, offsetMinutes: Int) { self.day = day; self.offsetMinutes = offsetMinutes }

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        day = try c.decode(Int.self); offsetMinutes = try c.decode(Int.self)
        observed = try c.decode(Double.self); usable = try c.decode(Double.self)
        usableExposure = try c.decode(Int.self); exposure = try c.decode(Int.self)
        largestGap = try c.decode(Int.self); flags = Flags(rawValue: try c.decode(Int.self))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(day); try c.encode(offsetMinutes)
        try c.encode(observed); try c.encode(usable)
        try c.encode(usableExposure); try c.encode(exposure)
        try c.encode(largestGap); try c.encode(flags.rawValue)
    }
}

enum UsageDailyRollup {
    static let retentionDays = 730
    static let maxRows = 732

    static func day(_ time: Int, offsetMinutes: Int) -> Int { floorDiv(time + offsetMinutes * 60, 86_400) }

    static func floorDiv(_ a: Int, _ b: Int) -> Int { a >= 0 ? a / b : -((-a + b - 1) / b) }

    /// Largest gap a rhythm interval may contain.
    static func gapLimit(_ key: QuotaKey) -> Int { key.durationMinutes <= 300 ? 1_800 : 7_200 }

    /// Rows for completed days (`day < today`) of these bins.
    static func rows(from bins: [UsageHistory.Bin], key: QuotaKey, today: Int) -> [UsageDailyRow] {
        var rows: [UsageDailyRow] = []
        var previousOffset: Int?
        for bin in bins {
            defer { previousOffset = bin.offsetMinutes }
            let day = day(bin.lastAt, offsetMinutes: bin.offsetMinutes)
            guard day < today else { continue }
            if rows.last.map({ $0.day != day || $0.offsetMinutes != bin.offsetMinutes }) ?? true {
                rows.append(UsageDailyRow(day: day, offsetMinutes: bin.offsetMinutes))
            }
            var row = rows.removeLast()
            if bin.flags.contains(.start) { row.flags.insert(.start) }
            if bin.flags.contains(.reset) { row.flags.insert(.reset) }
            if bin.flags.contains(.broken) { row.flags.insert(.broken) }
            if bin.flags.contains(.capped) { row.flags.insert(.capped) }
            if let from = bin.deltaFrom, bin.covered > 0 {
                let ambiguous = Self.day(from, offsetMinutes: bin.offsetMinutes) != day
                    || previousOffset.map { $0 != bin.offsetMinutes } ?? false
                let gap = bin.largestGap > gapLimit(key)
                row.observed += bin.delta
                row.exposure += bin.covered
                row.largestGap = max(row.largestGap, bin.largestGap)
                if ambiguous { row.flags.insert(.ambiguous) }
                if gap { row.flags.insert(.gap) }
                if !ambiguous, !gap, !bin.flags.contains(.capped), bin.delta >= 0 {
                    row.usable += bin.delta
                    row.usableExposure += bin.covered
                }
            }
            rows.append(row)
        }
        return rows
    }

    /// Replaces the days the bins still cover, keeps older frozen rows, applies retention.
    /// The earliest bin day may be partly pruned, so an existing row for it stays frozen.
    static func merge(_ existing: [UsageDailyRow], bins: [UsageHistory.Bin], key: QuotaKey, today: Int) -> [UsageDailyRow] {
        var result = existing
        if let first = bins.first {
            let firstDay = day(first.lastAt, offsetMinutes: first.offsetMinutes)
            let frozen = existing.contains { $0.day == firstDay }
            let fresh = rows(from: bins, key: key, today: today).filter { !(frozen && $0.day == firstDay) }
            let replaced = Set(fresh.map(\.day))
            result = existing.filter { !replaced.contains($0.day) } + fresh
            result.sort { ($0.day, $0.offsetMinutes) < ($1.day, $1.offsetMinutes) }
        }
        result.removeAll { $0.day <= today - retentionDays || $0.day >= today }
        if result.count > maxRows { result.removeFirst(result.count - maxRows) }
        return result
    }
}
