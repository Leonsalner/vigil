import AppKit
import Darwin
import Foundation
import IOKit.pwr_mgt

/// Other apps' sleep-blocking power assertions, as process names only (never assertion
/// names, pids or paths). Read in-process and read-only; nothing is stored.
public enum AwakeBlockers {
    public typealias Assertions = [Int32: [[String: Any]]]

    static let blockingTypes: Set<String> = ["PreventUserIdleSystemSleep", "NoIdleSleepAssertion", "PreventSystemSleep"]
    static let excludedProcesses: Set<String> = ["powerd", "WindowServer"]

    public static func read(
        excludingPID: Int32 = getpid(),
        copyAssertions: () -> Assertions? = copyLiveAssertions,
        name: (Int32) -> String? = runningName
    ) -> [String] {
        guard let assertions = copyAssertions() else { return [] }
        return filter(assertions, excludingPID: excludingPID, name: name)
    }

    /// Unique process names holding a blocking assertion, sorted case-insensitively.
    static func filter(_ assertions: Assertions, excludingPID: Int32, name: (Int32) -> String?) -> [String] {
        var names = Set<String>()
        for (pid, list) in assertions where pid != excludingPID {
            let blocking = list.filter { assertion in
                guard let type = assertion[kIOPMAssertionTypeKey] as? String, blockingTypes.contains(type) else { return false }
                return (assertion[kIOPMAssertionLevelKey] as? Int).map { $0 != 0 } ?? true
            }
            guard !blocking.isEmpty else { continue }
            let processName = blocking.lazy.compactMap { $0["Process Name"] as? String }.first ?? name(pid)
            guard let processName, !processName.isEmpty, !excludedProcesses.contains(processName) else { continue }
            names.insert(processName)
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// True when coreaudiod holds a sleep-blocking assertion: macOS's own "audio is running" signal (out or in).
    static func audioActive(_ assertions: Assertions, name: (Int32) -> String?) -> Bool {
        assertions.contains { pid, list in
            list.contains { assertion in
                guard let type = assertion[kIOPMAssertionTypeKey] as? String, blockingTypes.contains(type),
                      (assertion[kIOPMAssertionLevelKey] as? Int).map({ $0 != 0 }) ?? true else { return false }
                return ((assertion["Process Name"] as? String) ?? name(pid)) == "coreaudiod"
            }
        }
    }

    /// "Also keeping awake: Zoom" and "+2" for the rest, or nil when no app blocks sleep.
    /// The panel truncates the lead so the line never wraps; the count always stays visible.
    public static func lineParts(_ names: [String]) -> (lead: String, more: String?)? {
        guard let first = names.first else { return nil }
        return ("Also keeping awake: " + first, names.count > 1 ? "+\(names.count - 1)" : nil)
    }

    /// "Also keeping awake: Zoom +2", or nil when no app blocks sleep.
    public static func line(_ names: [String]) -> String? {
        lineParts(names).map { [$0.lead, $0.more].compactMap { $0 }.joined(separator: " ") }
    }

    /// The app's icon when it is a running app with that name; nil for daemons and tools.
    @MainActor
    static func icon(_ name: String) -> NSImage? {
        NSWorkspace.shared.runningApplications.first {
            $0.localizedName == name || $0.executableURL?.lastPathComponent == name
        }?.icon
    }

    public static func copyLiveAssertions() -> Assertions? {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let dictionary = unmanaged?.takeRetainedValue() as NSDictionary? else { return nil }
        var result: Assertions = [:]
        for (key, value) in dictionary {
            guard let pid = (key as? NSNumber)?.int32Value, let list = value as? [[String: Any]] else { continue }
            result[pid] = list
        }
        return result
    }

    public static func runningName(_ pid: Int32) -> String? {
        if let name = NSRunningApplication(processIdentifier: pid)?.localizedName { return name }
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
