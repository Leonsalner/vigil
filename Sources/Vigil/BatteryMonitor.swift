import Foundation
import IOKit.ps

private func vigilPowerSourceChanged(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let monitor = Unmanaged<BatteryMonitor>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async {
        monitor.refresh()
    }
}

@MainActor
public final class BatteryMonitor {
    public private(set) var reading: BatteryReading?
    public var onChange: (() -> Void)?

    nonisolated(unsafe) private var notificationSource: CFRunLoopSource?
    private let reader: () -> BatteryReading?

    public init(reader: @escaping () -> BatteryReading? = BatteryMonitor.readSystemBattery) {
        self.reader = reader
    }

    deinit {
        if let notificationSource {
            CFRunLoopSourceInvalidate(notificationSource)
        }
    }

    public func start() {
        refresh()
        guard notificationSource == nil,
              let unmanagedSource = IOPSNotificationCreateRunLoopSource(
                vigilPowerSourceChanged,
                Unmanaged.passUnretained(self).toOpaque()
              ) else {
            return
        }
        let source = unmanagedSource.takeRetainedValue()
        notificationSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    public func stop() {
        if let notificationSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), notificationSource, .commonModes)
            CFRunLoopSourceInvalidate(notificationSource)
            self.notificationSource = nil
        }
        onChange = nil
    }

    public func refresh() {
        let newReading = reader()
        guard newReading != reading else { return }
        reading = newReading
        onChange?()
    }

    nonisolated public static func readSystemBattery() -> BatteryReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        let descriptions = sources.compactMap {
            IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any]
        }
        return reading(from: descriptions)
    }

    /// Only the Mac's internal battery counts; a UPS or accessory battery never triggers the cutoff (B52).
    /// No internal battery (a desktop) reads as full on AC.
    nonisolated static func reading(from descriptions: [[String: Any]]) -> BatteryReading {
        for description in descriptions {
            guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? NSNumber,
                  let maximum = description[kIOPSMaxCapacityKey] as? NSNumber,
                  maximum.doubleValue > 0 else {
                continue
            }
            let percent = Int((current.doubleValue / maximum.doubleValue * 100).rounded())
            let state = description[kIOPSPowerSourceStateKey] as? String
            return BatteryReading(
                percent: min(100, max(0, percent)),
                isOnBatteryPower: state == kIOPSBatteryPowerValue
            )
        }

        return BatteryReading(percent: 100, isOnBatteryPower: false)
    }
}
