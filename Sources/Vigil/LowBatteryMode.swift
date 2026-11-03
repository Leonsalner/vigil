import Foundation

/// Vigil's low battery mode (1.0 scope amendment). While active, polling and usage refresh
/// only get slower and automatic graces are capped; manual and timed holds are unaffected.
public enum LowBatteryMode: Equatable, Hashable, Sendable {
    case off
    /// Follows macOS Low Power Mode, also when plugged in.
    case lowPowerMode
    case onBattery
    case below(Int)

    public static let all: [LowBatteryMode] = [.off, .lowPowerMode, .onBattery, .below(20), .below(30), .below(40)]
    public static let defaultMode: LowBatteryMode = .below(30)

    public init?(storageValue: String) {
        guard let mode = Self.all.first(where: { $0.storageValue == storageValue }) else { return nil }
        self = mode
    }

    public var storageValue: String {
        switch self {
        case .off: return "off"
        case .lowPowerMode: return "lowPowerMode"
        case .onBattery: return "onBattery"
        case .below(let percent): return "below\(percent)"
        }
    }

    public func isActive(battery: BatteryReading?, lowPowerMode: Bool = false) -> Bool {
        if self == .lowPowerMode { return lowPowerMode }
        guard let battery, battery.isOnBatteryPower else { return false }
        switch self {
        case .off, .lowPowerMode: return false
        case .onBattery: return true
        case .below(let threshold): return battery.percent < threshold
        }
    }
}

/// The Custom › values used while low battery mode is active.
public struct LowBatteryCustom: Equatable, Sendable {
    public static let availablePollIntervals: [TimeInterval] = [5, 10, 30, 60]
    public static let availableUsageCadences: [TimeInterval] = [5 * 60, 15 * 60, 30 * 60, 60 * 60]
    public static let availableGraceCaps: [TimeInterval] = [60, 2 * 60, 5 * 60]
    public static let defaults = LowBatteryCustom(pollInterval: 10, usageCadence: 15 * 60, graceCap: 60)

    public var pollInterval: TimeInterval
    public var usageCadence: TimeInterval
    public var graceCap: TimeInterval

    public init(pollInterval: TimeInterval, usageCadence: TimeInterval, graceCap: TimeInterval) {
        self.pollInterval = pollInterval
        self.usageCadence = usageCadence
        self.graceCap = graceCap
    }
}

/// The cadences and grace cap actually in effect. Never faster than the normal settings.
public struct LowBatteryEffective: Equatable, Sendable {
    public var pollInterval: TimeInterval
    public var usageCadence: TimeInterval
    public var graceCap: TimeInterval?

    public static func resolve(
        normalPollInterval: TimeInterval,
        normalUsageCadence: TimeInterval,
        custom: LowBatteryCustom,
        active: Bool
    ) -> LowBatteryEffective {
        guard active else {
            return LowBatteryEffective(pollInterval: normalPollInterval, usageCadence: normalUsageCadence, graceCap: nil)
        }
        return LowBatteryEffective(
            pollInterval: max(normalPollInterval, custom.pollInterval),
            usageCadence: max(normalUsageCadence, custom.usageCadence),
            graceCap: custom.graceCap
        )
    }
}
