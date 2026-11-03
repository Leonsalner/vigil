import Foundation
import Testing
@testable import Vigil

@Suite("Codex usage models")
struct CodexUsageTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("General Codex bucket wins and windows map by duration")
    func selectsGeneralBucket() throws {
        let json = """
        {"rateLimits":{"limitId":"legacy","primary":{"usedPercent":1,"windowDurationMins":300}},
         "rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":34,"windowDurationMins":10080,"resetsAt":1800007200},"secondary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1800003600}},
         "model":{"limitId":"model","primary":{"usedPercent":91,"windowDurationMins":300}}}}
        """
        let snapshot = try CodexUsageParser.snapshot(from: Data(json.utf8), receivedAt: now)
        #expect(snapshot.limitID == "codex")
        #expect(snapshot.fiveHour?.usedPercent == 12)
        #expect(snapshot.weekly?.usedPercent == 34)
        #expect(snapshot.fiveHour?.observedAt == now)
    }

    @Test("Legacy fallback accepts a missing ID but rejects a model ID")
    func legacyFallback() throws {
        let legacy = #"{"rateLimits":{"primary":{"usedPercent":22,"windowDurationMins":300}},"rateLimitsByLimitId":{"codex":null}}"#
        #expect(try CodexUsageParser.snapshot(from: Data(legacy.utf8), receivedAt: now).fiveHour?.usedPercent == 22)

        let model = #"{"rateLimits":{"limitId":"gpt-5","primary":{"usedPercent":22,"windowDurationMins":300}}}"#
        #expect(throws: CodexUsageError.self) {
            try CodexUsageParser.snapshot(from: Data(model.utf8), receivedAt: now)
        }
    }

    @Test("Malformed preferred bucket fails closed")
    func malformedPreferredBucket() {
        let json = #"{"rateLimits":{"primary":{"usedPercent":22,"windowDurationMins":300}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":-1,"windowDurationMins":300}}}}"#
        #expect(throws: CodexUsageError.self) {
            try CodexUsageParser.snapshot(from: Data(json.utf8), receivedAt: now)
        }
    }

    @Test("Duplicate durations and impossible reset dates are rejected")
    func invalidWindows() {
        let duplicate = #"{"rateLimits":{"primary":{"usedPercent":1,"windowDurationMins":300},"secondary":{"usedPercent":2,"windowDurationMins":300}}}"#
        #expect(throws: CodexUsageError.self) {
            try CodexUsageParser.snapshot(from: Data(duplicate.utf8), receivedAt: now)
        }
        let milliseconds = #"{"rateLimits":{"primary":{"usedPercent":1,"windowDurationMins":300,"resetsAt":9999999999999}}}"#
        #expect(throws: CodexUsageError.self) {
            try CodexUsageParser.snapshot(from: Data(milliseconds.utf8), receivedAt: now)
        }
    }

    @Test("Percent over one hundred is retained and only geometry clamps")
    func percentClamping() throws {
        let json = #"{"rateLimits":{"primary":{"usedPercent":123.5,"windowDurationMins":300}}}"#
        let snapshot = try CodexUsageParser.snapshot(from: Data(json.utf8), receivedAt: now)
        #expect(snapshot.fiveHour?.usedPercent == 123.5)
        #expect(snapshot.fiveHour?.barFraction == 1)
        #expect(snapshot.weekly == nil)
    }

    @Test("Row failure retains last good data and stale threshold is exact")
    func staleRetention() throws {
        let json = #"{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300},"secondary":{"usedPercent":34,"windowDurationMins":10080}}}"#
        let sample = try CodexUsageParser.snapshot(from: Data(json.utf8), receivedAt: now)
        var row = CodexUsageRow(account: .codex)
        row.apply(sample)
        row.apply(error: .timedOut)
        #expect(row.snapshot?.fiveHour?.usedPercent == 12)
        #expect(row.lastSuccess == now)
        #expect(row.isStale(elapsedSinceSuccess: 619) == true)
        row.failure = nil
        #expect(row.isStale(elapsedSinceSuccess: 619) == false)
        #expect(row.isStale(elapsedSinceSuccess: 620) == true)
    }
}

extension CodexUsageTests {
    private func bankedSnapshot(_ summary: Any?, at: Date? = nil, identity: String = "a") throws -> CodexUsageSnapshot {
        var root: [String: Any] = ["rateLimits": ["primary": ["usedPercent": 12, "windowDurationMins": 300]]]
        root["rateLimitResetCredits"] = summary
        return try CodexUsageParser.snapshot(from: JSONSerialization.data(withJSONObject: root),
                                            receivedAt: at ?? now, accountID: identity)
    }

    @Test("Banked count is authoritative; absent, null and invalid count remain unknown")
    func bankedCounts() throws {
        let invalid: [Any?] = [nil, NSNull(), "bad", [:], ["availableCount": true],
                               ["availableCount": -1], ["availableCount": 1.5], ["availableCount": "3"]]
        for summary in invalid {
            let snapshot = try bankedSnapshot(summary)
            #expect(snapshot.bankedResets == nil)
            #expect(snapshot.fiveHour?.usedPercent == 12)
        }
        for count in [0, 3, 900] {
            let details: [Any] = [NSNull(), "bad", [], [["status": "available", "expiresAt": 1_800_003_600]]]
            for details in details {
                let summary = try bankedSnapshot(["availableCount": count, "credits": details]).bankedResets
                #expect(summary?.count == count)
            }
            #expect(try bankedSnapshot(["availableCount": count]).bankedResets?.count == count)
        }
    }

    @Test("Soonest reported available expiry ignores status and invalid entries, keeps overdue dates")
    func bankedExpiry() throws {
        let credits: [Any] = [
            ["status": "redeemed", "expiresAt": 1_700_000_000],
            ["status": "redeeming", "expiresAt": 1_700_000_000],
            ["status": "unknown", "expiresAt": 1_700_000_000],
            ["status": "available", "expiresAt": true],
            ["status": "available", "expiresAt": -1],
            ["status": "available", "expiresAt": 999_999_999_999],
            ["status": "available", "expiresAt": NSNull()], "invalid detail",
            ["status": "available", "expiresAt": 1_800_003_600],
            ["status": "available", "expiresAt": 1_799_999_999],
        ]
        let summary = try bankedSnapshot(["availableCount": 12, "credits": credits]).bankedResets
        #expect(summary == BankedResets(count: 12, available: [
            BankedReset(expiry: now.addingTimeInterval(-1)), BankedReset(expiry: now.addingTimeInterval(3_600)),
            BankedReset(), BankedReset(), BankedReset(), BankedReset()
        ]))
    }

    @Test("Row carries summary, retains through failure/identity confirmation and clears fresh omission")
    func bankedRow() throws {
        let sample = try bankedSnapshot(["availableCount": 3])
        var row = CodexUsageRow(account: .codex)
        row.apply(sample)
        #expect(row.snapshot?.bankedResets?.count == 3)
        row.apply(error: .timedOut)
        #expect(row.snapshot?.bankedResets?.count == 3 && row.lastSuccess == now)
        let replacement = try bankedSnapshot(["availableCount": 1], at: now.addingTimeInterval(60), identity: "b")
        row.apply(replacement)
        #expect(row.previousAccount && row.snapshot?.bankedResets?.count == 3)
        row.apply(replacement)
        #expect(!row.previousAccount && row.snapshot?.bankedResets?.count == 1)
        row.apply(try bankedSnapshot(nil, at: now.addingTimeInterval(120), identity: "b"))
        #expect(row.snapshot?.bankedResets == nil && row.lastSuccess == now.addingTimeInterval(120))
        row.apply(error: .unsupportedAccount)
        #expect(row.snapshot == nil)
    }
}


extension CodexUsageTests {
    @Test("A preferred bucket with a model-scoped identity is not general Codex usage")
    func preferredModelBucketRejected() {
        let json = #"{"rateLimitsByLimitId":{"codex":{"limitId":"gpt-5","primary":{"usedPercent":91,"windowDurationMins":300}}}}"#
        #expect(throws: CodexUsageError.noGeneralBucket) {
            try CodexUsageParser.snapshot(from: Data(json.utf8))
        }
    }
}

extension CodexUsageTests {
    @Test("Zero, full and over-full weekly-only windows keep null, past and far-future reset instants")
    func weeklyOnlyResetExtremes() throws {
        for percent in [0.0, 100, 123.5] {
            for reset in [nil, 1_700_000_000.0, 253_402_300_799.0] {
                let window: [String: Any] = ["usedPercent": percent, "windowDurationMins": 10_080,
                                             "resetsAt": reset.map { $0 as Any } ?? NSNull()]
                let data = try JSONSerialization.data(withJSONObject: ["rateLimits": ["secondary": window]])
                let snapshot = try CodexUsageParser.snapshot(from: data, receivedAt: now)
                #expect(snapshot.fiveHour == nil)
                #expect(snapshot.weekly?.usedPercent == percent)
                #expect(snapshot.weekly?.resetsAt == reset.map(Date.init(timeIntervalSince1970:)))
                #expect(snapshot.weekly?.barFraction == min(1, percent / 100))
            }
        }
    }
}
