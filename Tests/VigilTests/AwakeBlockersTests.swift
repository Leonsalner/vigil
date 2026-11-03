import Foundation
import Testing
@testable import Vigil

@Suite("Awake blockers")
struct AwakeBlockersTests {
    func assertion(_ type: String, name: String? = "secret assertion text", process: String? = nil, level: Int? = 255) -> [String: Any] {
        var value: [String: Any] = ["AssertType": type]
        if let name { value["AssertName"] = name }
        if let process { value["Process Name"] = process }
        if let level { value["AssertLevel"] = level }
        return value
    }

    @Test("Only sleep-blocking types count; Vigil, powerd, WindowServer, display-only and background tasks are excluded")
    func filters() {
        let fixture: AwakeBlockers.Assertions = [
            10: [assertion("PreventUserIdleSystemSleep", process: "Claude")],
            11: [assertion("NoIdleSleepAssertion", process: "Siri AI")],
            12: [assertion("PreventSystemSleep", process: "backupd")],
            13: [assertion("PreventUserIdleDisplaySleep", process: "Safari")],
            14: [assertion("BackgroundTask", process: "mds")],
            15: [assertion("PreventUserIdleSystemSleep", process: "powerd")],
            16: [assertion("UserIsActive", process: "WindowServer"), assertion("PreventUserIdleSystemSleep", process: "WindowServer")],
            17: [assertion("PreventUserIdleSystemSleep", process: "Vigil")],
            18: [assertion("PreventUserIdleSystemSleep", process: "Off", level: 0)],
        ]
        let names = AwakeBlockers.read(excludingPID: 17, copyAssertions: { fixture }, name: { _ in "fallback" })
        #expect(names == ["backupd", "Claude", "Siri AI"])
    }

    @Test("Names fall back to the running app, dedupe, sort case-insensitively, and never include assertion text or pids")
    func namesOnly() {
        let fixture: AwakeBlockers.Assertions = [
            20: [assertion("PreventUserIdleSystemSleep"), assertion("PreventSystemSleep")],
            21: [assertion("PreventUserIdleSystemSleep", process: "zed")],
            22: [assertion("PreventUserIdleSystemSleep", process: "Zed")],
            23: [assertion("PreventUserIdleSystemSleep", process: "zed")],
            24: [assertion("PreventUserIdleSystemSleep")],
        ]
        let names = AwakeBlockers.read(excludingPID: 1, copyAssertions: { fixture }, name: { $0 == 20 ? "Music" : nil })
        #expect(names == ["Music", "zed", "Zed"] || names == ["Music", "Zed", "zed"])
        #expect(!names.contains { $0.contains("secret") || $0.contains("20") })
        #expect(AwakeBlockers.read(excludingPID: 1, copyAssertions: { nil }).isEmpty)
    }

    @Test("The line names the first app, then +N for the rest; empty is no line")
    func line() {
        #expect(AwakeBlockers.line([]) == nil)
        #expect(AwakeBlockers.line(["Zoom"]) == "Also keeping awake: Zoom")
        #expect(AwakeBlockers.line(["Claude", "Siri AI"]) == "Also keeping awake: Claude +1")
        #expect(AwakeBlockers.line(["A", "B", "C", "D", "E"]) == "Also keeping awake: A +4")
        let parts = AwakeBlockers.lineParts(["A", "B", "C"])
        #expect(parts?.lead == "Also keeping awake: A" && parts?.more == "+2")
        #expect(AwakeBlockers.lineParts(["A"])?.more == nil)
    }

    @Test("coreaudiod's sleep assertion means audio is active")
    func audioActive() {
        let audio = assertion("PreventUserIdleSystemSleep", process: "coreaudiod")
        #expect(AwakeBlockers.audioActive([815: [audio]], name: { _ in nil }))
        #expect(AwakeBlockers.audioActive([815: [assertion("PreventUserIdleSystemSleep")]], name: { _ in "coreaudiod" }))
        #expect(!AwakeBlockers.audioActive([815: [assertion("PreventUserIdleSystemSleep", process: "coreaudiod", level: 0)]], name: { _ in nil }))
        #expect(!AwakeBlockers.audioActive([90: [assertion("PreventUserIdleSystemSleep", name: "Playing audio", process: "Google Chrome")]],
                                           name: { _ in nil }))
        #expect(!AwakeBlockers.audioActive([:], name: { _ in "coreaudiod" }))
    }
}
