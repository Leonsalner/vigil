import Foundation
import Testing
@testable import Vigil

@Suite("Low battery mode")
struct LowBatteryModeTests {
    @Test("Activation truth table")
    func activation() {
        for mode in LowBatteryMode.all {
            #expect(!mode.isActive(battery: nil))
            #expect(!mode.isActive(battery: BatteryReading(percent: 1, isOnBatteryPower: false)))
        }
        #expect(!LowBatteryMode.off.isActive(battery: BatteryReading(percent: 1, isOnBatteryPower: true)))
        #expect(LowBatteryMode.onBattery.isActive(battery: BatteryReading(percent: 100, isOnBatteryPower: true)))
        for threshold in [20, 30, 40] {
            let mode = LowBatteryMode.below(threshold)
            #expect(mode.isActive(battery: BatteryReading(percent: threshold - 1, isOnBatteryPower: true)))
            #expect(!mode.isActive(battery: BatteryReading(percent: threshold, isOnBatteryPower: true)))
        }
    }

    @Test("With Low Power Mode is active only while the flag is on, plugged in or not")
    func lowPowerMode() {
        for battery in [nil, BatteryReading(percent: 90, isOnBatteryPower: false), BatteryReading(percent: 5, isOnBatteryPower: true)] {
            #expect(LowBatteryMode.lowPowerMode.isActive(battery: battery, lowPowerMode: true))
            #expect(!LowBatteryMode.lowPowerMode.isActive(battery: battery, lowPowerMode: false))
            #expect(!LowBatteryMode.off.isActive(battery: battery, lowPowerMode: true))
        }
        #expect(MenuLabels.lowBatteryMode(.lowPowerMode) == "With Low Power Mode")
    }

    @Test("A Low Power Mode change notification re-evaluates the store")
    @MainActor
    func lowPowerModeNotification() async {
        nonisolated(unsafe) var flag = false
        let threads = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-test"),
            batteryMonitor: BatteryMonitor(reader: { nil }), isLowPowerMode: { flag })
        threads.lowBatteryMode = .lowPowerMode
        #expect(!threads.lowBatteryActive)
        flag = true
        NotificationCenter.default.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        for _ in 0..<20 where !threads.lowBatteryActive { await Task.yield() }
        #expect(threads.lowBatteryActive)
        flag = false
        NotificationCenter.default.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        for _ in 0..<20 where threads.lowBatteryActive { await Task.yield() }
        #expect(!threads.lowBatteryActive)
    }

    @Test("Storage values round-trip and the default is Below 30%")
    func storageValues() {
        #expect(LowBatteryMode.all.map(\.storageValue) == ["off", "lowPowerMode", "onBattery", "below20", "below30", "below40"])
        for mode in LowBatteryMode.all {
            #expect(LowBatteryMode(storageValue: mode.storageValue) == mode)
        }
        #expect(LowBatteryMode(storageValue: "below25") == nil)
        #expect(LowBatteryMode.defaultMode == .below(30))
    }

    @Test("Effective values are never faster than normal, and inactive restores normal")
    @MainActor
    func effectiveNeverFaster() {
        for normalPoll in ThreadStore.availableIntervals {
            for customPoll in LowBatteryCustom.availablePollIntervals {
                for normalUsage in SettingsStore.availableUsageCadences {
                    for customUsage in LowBatteryCustom.availableUsageCadences {
                        let custom = LowBatteryCustom(pollInterval: customPoll, usageCadence: customUsage, graceCap: 120)
                        let active = LowBatteryEffective.resolve(
                            normalPollInterval: normalPoll, normalUsageCadence: normalUsage, custom: custom, active: true)
                        #expect(active.pollInterval >= normalPoll && active.pollInterval >= customPoll)
                        #expect(active.usageCadence >= normalUsage && active.usageCadence >= customUsage)
                        #expect(active.graceCap == 120)
                        let inactive = LowBatteryEffective.resolve(
                            normalPollInterval: normalPoll, normalUsageCadence: normalUsage, custom: custom, active: false)
                        #expect(inactive == LowBatteryEffective(pollInterval: normalPoll, usageCadence: normalUsage, graceCap: nil))
                    }
                }
            }
        }
    }

    @Test("Custom defaults and options match the approved prototype")
    func customDefaults() {
        #expect(LowBatteryCustom.defaults == LowBatteryCustom(pollInterval: 30, usageCadence: 900, graceCap: 60))
        #expect(LowBatteryCustom.availablePollIntervals == [5, 10, 30, 60])
        #expect(LowBatteryCustom.availableUsageCadences == [300, 900, 1800, 3600])
        #expect(LowBatteryCustom.availableGraceCaps == [60, 120, 300])
    }
}

@Suite("Claude model limits")
struct ClaudeModelLimitsTests {
    private func model(_ id: String, observedAt: Date) -> ClaudeModelWindow {
        ClaudeModelWindow(
            id: id, displayName: id,
            window: UsageWindow(durationMinutes: 10_080, usedPercent: 40, resetsAt: nil, observedAt: observedAt)
        )
    }

    @Test("Resolve table for every setting with and without reported model limits")
    func resolveTable() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        // A retained window from an older reading still counts and keeps its own observation time.
        let models = [model("opus", observedAt: now), model("sonnet", observedAt: now.addingTimeInterval(-7_200))]
        for setting in ClaudeModelLimitsSetting.allCases {
            #expect(ClaudeModelLimitsPresentation.resolve(setting, models: []) == .hidden)
        }
        #expect(ClaudeModelLimitsPresentation.resolve(.automatic, models: models) == .fullBars(models))
        #expect(ClaudeModelLimitsPresentation.resolve(.hidden, models: models) == .hidden)
        #expect(ClaudeModelLimitsPresentation.resolve(.textOnly, models: models) == .textOnly(count: 2))
        guard case .fullBars(let bars) = ClaudeModelLimitsPresentation.resolve(.fullBars, models: models) else {
            Issue.record("expected full bars")
            return
        }
        #expect(bars == models)
        #expect(bars[1].window.age(at: now) == 7_200)
    }

    @Test("Battery reading uses only the internal battery; a UPS or accessory never triggers the cutoff")
    func internalBatteryOnly() {
        let ups: [String: Any] = ["Type": "UPS", "Current Capacity": 10, "Max Capacity": 100,
                                  "Power Source State": "Battery Power"]
        let mouse: [String: Any] = ["Type": "Accessory Source", "Current Capacity": 5, "Max Capacity": 100,
                                    "Power Source State": "Battery Power"]
        let builtIn: [String: Any] = ["Type": "InternalBattery", "Current Capacity": 80, "Max Capacity": 100,
                                       "Power Source State": "AC Power"]
        #expect(BatteryMonitor.reading(from: [ups, mouse, builtIn]) == BatteryReading(percent: 80, isOnBatteryPower: false))
        // A desktop with only a UPS reads as full on AC.
        #expect(BatteryMonitor.reading(from: [ups]) == BatteryReading(percent: 100, isOnBatteryPower: false))
        let draining: [String: Any] = ["Type": "InternalBattery", "Current Capacity": 9, "Max Capacity": 100,
                                       "Power Source State": "Battery Power"]
        #expect(BatteryMonitor.reading(from: [draining]) == BatteryReading(percent: 9, isOnBatteryPower: true))
    }
}
