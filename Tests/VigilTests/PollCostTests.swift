import Combine
import Foundation
import Observation
import Testing
@testable import Vigil

/// Per-poll cost guards for the T3 thread read (CPU spin, 2026-12-10).
@Suite("Poll cost")
struct PollCostTests {
    /// The parser Vigil shipped before 2026-12-10, kept as the reference.
    static func formatterParse(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    @Test("Timestamp parsing matches the formatter parser on the forms T3 and providers write")
    func parserMatchesFormatter() {
        let inputs = [
            "2026-12-10T11:17:50.240Z", "2026-12-10T11:17:50Z", "2026-12-10T11:17:50.2Z",
            "2026-12-10T11:17:50.240123Z", "2026-12-10T15:00:00.123456+00:00",
            "2026-12-10T12:17:50+01:00", "2026-12-10T12:17:50.5+01:00", "2026-12-10T12:17:50+0100",
            "2026-12-10T11:17:50-00:00", "2026-12-10T11:17:50+01", "2026-12-10T11:17:50,240Z",
            " 2026-12-10T11:17:50Z\n", "9999-01-01T00:00:00Z", "0001-01-01T00:00:00Z", "1970-01-01T00:00:00Z",
            "2026-02-30T11:17:50Z", "2026-12-10T24:00:00Z", "2026-12-10T11:17:50.240Zjunk",
            "2026-12-10 11:17:50Z", "2026-12-10", "2026-12-10T11:17:50", "garbage", "",
            "2026-12-10t11:17:50z", "2026-12-10T11:17:50.Z", "+2026-12-10T11:17:50Z",
        ]
        for input in inputs {
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = trimmed.isEmpty ? nil : Self.formatterParse(trimmed)
            for actual in [StateDeriver.parseISO8601(input), ClaudeUsageParser.parseISO8601(input)] {
                switch (expected, actual) {
                case (nil, nil): break
                case let (e?, a?): #expect(abs(e.timeIntervalSince(a)) < 0.001, "\(input)")
                default: Issue.record("\(input.debugDescription): expected \(String(describing: expected)), got \(String(describing: actual))")
                }
            }
        }
        // Known divergences on forms no source writes: sub-millisecond precision is kept,
        // a leap second parses, and 10-digit fractions or a space before Z do not.
        #expect(StateDeriver.parseISO8601("2026-12-10T11:17:50.240123Z")?.timeIntervalSince1970 == 1_796_901_470.240123)
        #expect(StateDeriver.parseISO8601("2026-12-10T11:17:60Z") != nil)
        #expect(StateDeriver.parseISO8601("2026-12-10T11:17:50.1234567890Z") == nil)
        #expect(StateDeriver.parseISO8601("2026-12-10T11:17:50 Z") == nil)
    }

    @Test("Deriving 3,000 thread summaries stays far below the old per-row formatter cost")
    func deriveThousandsQuickly() {
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let stamp = { (offset: Double) in style.format(base.addingTimeInterval(offset)) }
        let records = (0..<3000).map { i in
            RawThreadRecord(
                threadId: "t\(i)", title: "Thread \(i)", projectId: nil, projectTitle: nil,
                updatedAtString: stamp(Double(-i * 37)),
                snoozedUntilString: i % 100 == 0 ? stamp(3600) : nil,
                pendingApprovalCount: 0, pendingUserInputCount: 0, hasActionableProposedPlan: false,
                hasRunning: i < 5, runningSinceString: i < 5 ? stamp(0) : nil, hasUnknownTurnState: false
            )
        }
        #expect(StateDeriver.parseISO8601(records[1].updatedAtString) == base.addingTimeInterval(-37))
        let elapsed = ContinuousClock().measure {
            for record in records {
                _ = StateDeriver.deriveSummary(from: record, now: base, existingSummary: nil, hadReadGap: false)
            }
        }
        // Debug build: ~1.4 s with a formatter per call, a few ms now.
        #expect(elapsed < .milliseconds(250))
    }

    @Test("An unchanged keep-awake decision is not republished every second")
    @MainActor func unchangedDecisionNotRepublished() {
        let assertion = PowerAssertionController(operations: .init(create: { _ in (0, 7) }, rename: { _, _ in 0 }, release: { _ in 0 }))
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-poll-cost"), powerAssertion: assertion,
                                batteryMonitor: BatteryMonitor(reader: { nil }))
        let now = Date()
        store.evaluateKeepAwake(now: now)
        var published = 0
        let subscription = store.$keepAwakeDecision.dropFirst().sink { _ in published += 1 }
        for second in 1...5 { store.evaluateKeepAwake(now: now.addingTimeInterval(Double(second))) }
        #expect(published == 0)
        store.hold = .untilDismissed
        store.evaluateKeepAwake(now: now.addingTimeInterval(6))
        #expect(published == 1)
        subscription.cancel()
    }

    @Test("Visible time labels tick without invalidating the entire thread store")
    @MainActor func relativeTimeTickGated() async {
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-poll-cost"),
                                batteryMonitor: BatteryMonitor(reader: { nil }))
        var published = 0
        let subscription = store.objectWillChange.sink { published += 1 }
        for visible in [true, false] {
            store.showsRelativeTimes = { visible }
            await confirmation(expectedCount: visible ? 1 : 0) { changed in
                _ = withObservationTracking {
                    store.relativeTime.now
                } onChange: {
                    changed()
                }
                store.relativeTimeTick()
            }
        }
        #expect(published == 0)
        store.hold = .untilDismissed
        #expect(published > 0)
        subscription.cancel()
    }
}
