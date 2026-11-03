import Foundation

/// Identity-free quota key, shared by panel selection and the local history cache.
struct QuotaKey: Hashable, Codable, Sendable {
    let provider: String
    let slot: String
    let durationMinutes: Int
    var modelID: String? = nil
}

/// PF1 math uses the observation's clock. Display time only expires the result.
struct QuotaPace: Equatable {
    enum Position: String {
        case below = "Below even pace"
        case on = "At even pace"
        case above = "Above even pace"
        case unknown = "Pace unknown"

        var symbol: String? {
            switch self {
            case .below: "arrow.down.right"
            case .on: "arrow.right"
            case .above: "arrow.up.right"
            case .unknown: nil
            }
        }
    }

    enum Invalidation: String, Codable {
        case usageDropped = "Usage dropped without a reset"
        case resetChanged = "Reset time changed unexpectedly"

        // Raw values are persisted in quota history; keep them stable and show this instead.
        var text: String {
            switch self {
            case .usageDropped: rawValue
            case .resetChanged: "Provider moved the reset time"
            }
        }
    }

    enum Projection: Equatable {
        case runsOut(lead: TimeInterval)
        case aroundReset
        case lasts(remaining: Double)
        case limitReached
        case resetDue
        case unavailable
        case tooEarly
        case collecting
        case tooLittle
        case invalidated(Invalidation)

        var text: String {
            switch self {
            case .runsOut(let lead): "Runs out ~\(QuotaPace.lead(lead)) before reset"
            case .aroundReset: "Reaches the limit around reset"
            case .lasts(let remaining): "Lasts until reset · ~\(Int(remaining.rounded()))% left"
            case .limitReached: "Limit reached"
            case .resetDue: "Reset due · awaiting refresh"
            case .unavailable: "Not available for this reading"
            case .tooEarly: "Too early in this window"
            case .collecting: "Collecting history"
            case .tooLittle: "Too little measured change"
            case .invalidated: "Not available this window"
            }
        }

        var isAtRisk: Bool {
            if case .runsOut(let lead) = self { return lead >= 3_600 }
            return false
        }
    }

    struct Measurement: Equatable {
        let used: Double
        let at: Date
    }

    struct Evidence {
        var invalidation: Invalidation? = nil
        var recent: [Measurement] = []
    }

    let position: Position
    let elapsedPercent: Double?
    let average: Projection
    let recent: Projection
    let recentSpan: TimeInterval?
    let recentIncrease: Double?
    let isAtRisk: Bool

    init(window: UsageWindow, fresh: Bool, now: Date, evidence: Evidence = Evidence()) {
        var position = Position.unknown
        var elapsedPercent: Double?
        var average = Projection.unavailable
        var recent = Projection.unavailable
        var span: TimeInterval?
        var increase: Double?
        let duration = Double(window.durationMinutes) * 60
        if let reset = window.resetsAt, reset.timeIntervalSince1970.isFinite, reset <= now {
            average = .resetDue
            recent = .resetDue
        } else if fresh, let reset = window.resetsAt,
                  now.timeIntervalSince1970.isFinite, reset.timeIntervalSince1970.isFinite,
                  window.observedAt.timeIntervalSince1970.isFinite,
                  window.usedPercent.isFinite, window.usedPercent >= 0, duration > 0 {
            let left = reset.timeIntervalSince(window.observedAt)
            if left > 0, left <= duration {
                let elapsed = duration - left
                let percent = 100 * elapsed / duration
                elapsedPercent = percent
                let difference = window.usedPercent - percent
                position = abs(difference) <= 2 ? .on : (difference < 0 ? .below : .above)
                if window.usedPercent >= 100 {
                    average = .limitReached
                    recent = .limitReached
                } else {
                    if let invalidation = evidence.invalidation {
                        average = .invalidated(invalidation)
                    } else if let rate = Self.averageRate(used: window.usedPercent, elapsed: elapsed, duration: duration) {
                        average = Self.project(used: window.usedPercent, rate: rate, left: left)
                    } else {
                        average = .tooEarly
                    }
                    let horizon = Self.horizon(minutes: window.durationMinutes)
                    let samples = evidence.recent.filter {
                        $0.at >= window.observedAt.addingTimeInterval(-horizon) && $0.at <= window.observedAt
                    }
                    recent = .collecting
                    if let first = samples.first, let last = samples.last,
                       last.at == window.observedAt, last.used == window.usedPercent {
                        let measuredSpan = last.at.timeIntervalSince(first.at)
                        let delta = last.used - first.used
                        span = measuredSpan
                        increase = delta
                        if let rate = Self.recentRate(samples, horizon: horizon) {
                            recent = Self.project(used: window.usedPercent, rate: rate, left: left)
                        } else {
                            recent = .tooLittle
                        }
                    }
                }
            }
        }
        self.position = position
        self.elapsedPercent = elapsedPercent
        self.average = average
        self.recent = recent
        recentSpan = span
        recentIncrease = increase
        isAtRisk = window.usedPercent >= 80 && (average.isAtRisk || recent.isAtRisk)
    }

    static func horizon(minutes: Int) -> TimeInterval {
        switch minutes {
        case 10_080: 86_400
        case 300: 3_600
        default: Double(minutes) * 60 / 5
        }
    }

    /// PF1's window-average rate (% per second), with its guards; also scored by LF1 replay.
    static func averageRate(used: Double, elapsed: TimeInterval, duration: TimeInterval) -> Double? {
        guard elapsed > 0, elapsed >= duration * 0.05, used >= 2 else { return nil }
        return used / elapsed
    }

    /// PF1's recent-measured rate over samples ending at the reading, with its guards.
    static func recentRate(_ samples: [Measurement], horizon: TimeInterval) -> Double? {
        guard let first = samples.first, let last = samples.last,
              zip(samples, samples.dropFirst()).allSatisfy({ $0.at < $1.at }) else { return nil }
        let span = last.at.timeIntervalSince(first.at)
        let delta = last.used - first.used
        guard span >= horizon / 2, delta >= 2 else { return nil }
        return delta / span
    }

    static func project(used: Double, rate: Double, left: TimeInterval) -> Projection {
        guard rate.isFinite, rate > 0 else { return .tooLittle }
        let projected = used + rate * left
        if projected > 101 { return .runsOut(lead: left - (100 - used) / rate) }
        if projected >= 99 { return .aroundReset }
        return .lasts(remaining: 100 - projected)
    }

    /// How long before reset a projection runs out: "45m", "7h", "4d 11h".
    static func lead(_ seconds: TimeInterval) -> String {
        let hours = Int((seconds / 3_600).rounded())
        guard hours >= 24 else { return interval(seconds) }
        return hours % 24 == 0 ? "\(hours / 24)d" : "\(hours / 24)d \(hours % 24)h"
    }

    static func interval(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes < 60 ? "\(max(1, minutes))m" : "\(Int((seconds / 3_600).rounded()))h"
    }
}
