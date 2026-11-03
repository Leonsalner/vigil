import Foundation
import Testing
@testable import Vigil

@Suite("Quota pace")
struct QuotaPaceTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func window(_ used: Double = 30, elapsed: Double = 0.5, minutes: Int = 10_080) -> UsageWindow {
        UsageWindow(durationMinutes: minutes, usedPercent: used,
                    resetsAt: now.addingTimeInterval(Double(minutes) * 60 * (1 - elapsed)), observedAt: now)
    }

    @Test("Elapsed and average use observation time, display time only suppresses expired results")
    func observationTime() {
        let w = window()
        let pace = QuotaPace(window: w, fresh: true, now: now.addingTimeInterval(3_600))
        #expect(pace.elapsedPercent == 50)
        #expect(pace.position == .below)
        #expect(pace.average == .lasts(remaining: 40))
        #expect(pace.recent == .collecting)
        let due = QuotaPace(window: w, fresh: true, now: w.resetsAt!)
        #expect(due.average == .resetDue && due.recent == .resetDue && due.elapsedPercent == nil)
        #expect(!due.isAtRisk)
    }

    @Test("Inclusive two-point position boundaries", arguments: [47.99, 48, 50, 52, 52.01])
    func position(_ used: Double) {
        let pace = QuotaPace(window: window(used), fresh: true, now: now)
        #expect(pace.position == (used < 48 ? .below : (used > 52 ? .above : .on)))
    }

    @Test("Stale, invalid usage, duration, date and reset metadata cannot imply pace")
    func unknown() {
        var cases = [window(.nan), window(.infinity), window(-1), window(elapsed: -0.01), window(elapsed: 0, minutes: 0)]
        cases += [UsageWindow(durationMinutes: 300, usedPercent: 20, resetsAt: nil, observedAt: now),
                  UsageWindow(durationMinutes: 300, usedPercent: 20, resetsAt: now.addingTimeInterval(100), observedAt: Date(timeIntervalSince1970: .nan))]
        for w in cases {
            let p = QuotaPace(window: w, fresh: true, now: now)
            #expect(p.position == .unknown && p.elapsedPercent == nil && !p.isAtRisk)
        }
        let stale = QuotaPace(window: window(90), fresh: false, now: now)
        #expect(stale.position == .unknown && stale.average == .unavailable && !stale.isAtRisk)
    }

    @Test("Average gates include exactly five percent elapsed and two percent used")
    func gates() {
        #expect(QuotaPace(window: window(2, elapsed: 0), fresh: true, now: now).average == .tooEarly)
        #expect(QuotaPace(window: window(2, elapsed: 0.049), fresh: true, now: now).average == .tooEarly)
        #expect(QuotaPace(window: window(1.99, elapsed: 0.05), fresh: true, now: now).average == .tooEarly)
        #expect(QuotaPace(window: window(2, elapsed: 0.05), fresh: true, now: now).average == .lasts(remaining: 60))
        let reached = QuotaPace(window: window(100, elapsed: 0), fresh: true, now: now)
        #expect(reached.average == .limitReached && reached.recent == .limitReached && !reached.isAtRisk)
    }

    @Test("Projection 99 and 101 boundaries are evaluated before rounding")
    func projections() {
        if case .lasts(let left) = QuotaPace.project(used: 50, rate: 48.99 / 100, left: 100) {
            #expect(abs(left - 1.01) < 0.0001)
        } else { Issue.record("Expected remaining quota") }
        #expect(QuotaPace.project(used: 50, rate: 0.49, left: 100) == .aroundReset)
        #expect(QuotaPace.project(used: 50, rate: 0.51, left: 100) == .aroundReset)
        if case .runsOut = QuotaPace.project(used: 50, rate: 0.51001, left: 100) {} else { Issue.record("Expected early exhaustion") }
    }

    @Test("Illustrative weekly burst yields independent average and recent projections")
    func burst() throws {
        let w = window()
        let samples = [QuotaPace.Measurement(used: 5, at: now.addingTimeInterval(-86_400)), .init(used: 30, at: now)]
        let pace = QuotaPace(window: w, fresh: true, now: now, evidence: .init(recent: samples))
        #expect(pace.average == .lasts(remaining: 40))
        guard case .runsOut(let lead) = pace.recent else { Issue.record("Expected burst exhaustion"); return }
        #expect(abs(lead / 3_600 - 16.8) < 0.001)
        #expect(pace.recentSpan == 86_400 && pace.recentIncrease == 25)
        #expect(!pace.isAtRisk) // below the 80% escalation threshold
    }

    @Test("Recent horizon, half-span, delta and ordering gates")
    func recentGates() {
        let w = window(80, minutes: 300)
        func pace(_ samples: [QuotaPace.Measurement]) -> QuotaPace {
            QuotaPace(window: w, fresh: true, now: now, evidence: .init(recent: samples))
        }
        let current = QuotaPace.Measurement(used: 80, at: now)
        #expect(pace([current]).recent == .tooLittle)
        #expect(pace([.init(used: 70, at: now.addingTimeInterval(-1_799)), current]).recent == .tooLittle)
        #expect(pace([.init(used: 78.01, at: now.addingTimeInterval(-1_800)), current]).recent == .tooLittle)
        #expect(pace([.init(used: 78, at: now.addingTimeInterval(-1_800)), current]).recent == .lasts(remaining: 10))
        #expect(pace([.init(used: 10, at: now.addingTimeInterval(-3_601)), current]).recent == .tooLittle)
        #expect(pace([current, current]).recent == .tooLittle)
        #expect(pace([.init(used: 60, at: now.addingTimeInterval(1))]).recent == .collecting)
        #expect(QuotaPace.horizon(minutes: 600) == 7_200)
    }

    @Test("At-risk uses unrounded one-hour lead and minimum usage, with either projection")
    func risk() {
        #expect(QuotaPace.Projection.runsOut(lead: 3_600).isAtRisk)
        #expect(!QuotaPace.Projection.runsOut(lead: 3_599.99).isAtRisk)
        #expect(QuotaPace(window: window(80, elapsed: 0.5, minutes: 300), fresh: true, now: now).isAtRisk)
        #expect(!QuotaPace(window: window(79.99, elapsed: 0.5, minutes: 300), fresh: true, now: now).isAtRisk)
        let evidence = QuotaPace.Evidence(invalidation: .usageDropped, recent: [
            .init(used: 20, at: now.addingTimeInterval(-1_800)), .init(used: 80, at: now)
        ])
        let p = QuotaPace(window: window(80, elapsed: 0.5, minutes: 300), fresh: true, now: now, evidence: evidence)
        #expect(p.average == .invalidated(.usageDropped) && p.isAtRisk)
    }
}
