import Foundation
import Testing
@testable import Vigil

@Suite("pmset -g SleepDisabled readback")
struct PmsetReadbackTests {
    @Test("Readback parser: single block, absent line, values, duplicates, malformed, missing header, oversize, failures")
    func readbackParser() {
        func parse(_ text: String, exit: Int32 = 0, truncated: Bool = false) -> ReadOutcome {
            PmsetReadback.parse(stdout: Data(text.utf8), exitStatus: exit, truncated: truncated)
        }
        let header = "System-wide power settings:\n"
        let tail = "Currently in use:\n standby              1\n sleep                1\n"
        #expect(parse(header + " SleepDisabled\t\t1\n" + tail) == .value(.one))
        #expect(parse(header + " SleepDisabled\t\t0\n" + tail) == .value(.zero))
        #expect(parse(header + tail) == .value(.absent))
        #expect(parse(header + " SleepDisabled\t\t1\n SleepDisabled\t\t1\n") == .unknown)
        #expect(parse(header + " SleepDisabled\t\t2\n") == .unknown)
        #expect(parse(header + " SleepDisabled\n") == .unknown)
        #expect(parse(header + header + tail) == .unknown)
        #expect(parse(tail) == .unknown)
        #expect(parse(header + tail + " SleepDisabled\t\t1\n") == .unknown)
        #expect(parse(header + tail, exit: 1) == .unknown)
        #expect(parse(header + tail, truncated: true) == .unknown)
        #expect(PmsetReadback.parse(stdout: Data(repeating: 0x20, count: 70_000), exitStatus: 0, truncated: false) == .unknown)
    }
}
