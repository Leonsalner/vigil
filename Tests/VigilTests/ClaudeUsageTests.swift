import Foundation
import Testing
@testable import Vigil

@Suite("Claude usage parsing and merge")
struct ClaudeUsageTests {
    private let subscriber = ClaudeAccountInfo(email: "a@example.test", apiProvider: "firstParty")
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func parse(
        _ json: String, account: ClaudeAccountInfo? = nil, at date: Date? = nil
    ) throws -> ClaudeUsageReading {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return try ClaudeUsageParser.reading(from: object, account: account ?? subscriber, receivedAt: date ?? t0, claudeVersion: "2.1.278")
    }

    private func expectError(_ expected: ClaudeUsageError, _ json: String, account: ClaudeAccountInfo? = nil) {
        #expect(throws: expected) { try parse(json, account: account) }
    }

    private let full = #"""
    {"subscription_type":"max","rate_limits_available":true,"session":{},"behaviors":null,
     "rate_limits":{"five_hour":{"utilization":12,"resets_at":"2027-01-15T08:00:00.123Z"},
                    "seven_day":{"utilization":34,"resets_at":"2027-01-20T08:00:00+00:00"},
                    "seven_day_opus":{"utilization":99,"resets_at":null},
                    "extra_usage":{"is_enabled":false},"unknown_future":{"x":1},
                    "model_scoped":[{"display_name":"Fable","utilization":56,"resets_at":"2027-01-20T08:00:00Z"}]}}
    """#

    @Test("Full response maps 5h, weekly and model-scoped windows; model_scoped wins over legacy")
    func fullResponse() throws {
        let reading = try parse(full)
        #expect(reading.fiveHour.window?.usedPercent == 12)
        #expect(reading.fiveHour.window?.durationMinutes == 300)
        #expect(reading.fiveHour.window?.resetsAt != nil)
        #expect(reading.weekly.window?.usedPercent == 34)
        #expect(reading.weekly.window?.durationMinutes == 10_080)
        #expect(reading.modelScoped?.map(\.id) == ["fable"])
        #expect(reading.modelScoped?.first?.window.usedPercent == 56)
        #expect(reading.legacyModels.isEmpty)
        #expect(reading.subscriptionType == "max")
    }

    @Test("Empty model_scoped means no model windows")
    func emptyModelScoped() throws {
        let reading = try parse(#"{"subscription_type":"pro","rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":1,"resets_at":null},"model_scoped":[]}}"#)
        #expect(reading.modelScoped == [])
        #expect(reading.weekly == .absent)
        #expect(reading.fiveHour.window?.resetsAt == nil)
    }

    @Test("Model-scoped limits ignore malformed legacy fields that they supersede")
    func modelScopedIgnoresLegacy() throws {
        for scoped in ["[]", #"[{"display_name":"Fable","utilization":56,"resets_at":null}]"#] {
            let reading = try parse(#"{"rate_limits_available":true,"rate_limits":{"model_scoped":"# + scoped + #", "seven_day_opus":"obsolete", "seven_day_sonnet":{"utilization":-1}}}"#)
            #expect(reading.modelScoped != nil)
            #expect(reading.legacyModels.isEmpty)
        }
    }

    @Test("Absent model_scoped falls back to legacy Opus/Sonnet windows")
    func legacyFallback() throws {
        let reading = try parse(#"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"seven_day_opus":{"utilization":40,"resets_at":null},"seven_day_sonnet":null}}"#)
        #expect(reading.modelScoped == nil)
        #expect(reading.legacyModels["opus"]?.report.window?.usedPercent == 40)
        #expect(reading.legacyModels["sonnet"]?.report == .notReported)
    }

    @Test("Null windows and null utilization are not reported, never 0%")
    func nullWindows() throws {
        let reading = try parse(#"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":null,"seven_day":{"utilization":null,"resets_at":null},"model_scoped":[{"display_name":"Fable","utilization":null,"resets_at":null}]}}"#)
        #expect(reading.fiveHour == .notReported)
        #expect(reading.weekly == .notReported)
        #expect(reading.modelScoped == [])
    }

    @Test("Utilization above 100 stays truthful while the bar clamps")
    func overHundred() throws {
        let window = try #require(try parse(#"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":130.5,"resets_at":null}}}"#).fiveHour.window)
        #expect(window.usedPercent == 130.5)
        #expect(window.barFraction == 1)
    }

    @Test("Zero, full and over-full windows preserve percentages and past or distant reset instants")
    func percentAndResetBoundaries() throws {
        for percent in [0, 100, 1000] {
            for reset in ["2000-01-01T00:00:00Z", "9999-01-01T00:00:00Z"] {
                let reading = try parse(#"{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":\#(percent),"resets_at":"\#(reset)"}}}"#)
                #expect(reading.fiveHour.window?.usedPercent == Double(percent))
                #expect(reading.fiveHour.window?.resetsAt == ClaudeUsageParser.parseISO8601(reset))
            }
        }
        #expect(ClaudeUsageParser.parseISO8601("2027-01-15T08:00:00+02:00") == ClaudeUsageParser.parseISO8601("2027-01-15T06:00:00Z"))
        expectError(.invalidLimits, #"{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":1001}}}"#)
    }

    @Test("Negative, non-numeric, boolean and unparseable values reject the response")
    func invalidValues() {
        for bad in [
            #"{"utilization":-1,"resets_at":null}"#,
            #"{"utilization":"12","resets_at":null}"#,
            #"{"utilization":true,"resets_at":null}"#,
            #"{"utilization":12,"resets_at":"tomorrow"}"#,
            #"{"utilization":12,"resets_at":1900000000}"#,
            #"[1]"#,
        ] {
            expectError(.invalidLimits, #"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":"# + bad + "}}")
        }
    }

    @Test("Model IDs normalize; empty or duplicate IDs and a non-array model_scoped reject")
    func modelIDs() throws {
        let reading = try parse(#"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"model_scoped":[{"display_name":"  Fable ","utilization":1,"resets_at":null}]}}"#)
        #expect(reading.modelScoped?.first?.id == "fable")
        #expect(reading.modelScoped?.first?.displayName == "Fable")
        expectError(.invalidLimits, #"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"model_scoped":[{"display_name":"Fable","utilization":1,"resets_at":null},{"display_name":"fable","utilization":2,"resets_at":null}]}}"#)
        expectError(.invalidLimits, #"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"model_scoped":[{"display_name":"  ","utilization":1,"resets_at":null}]}}"#)
        expectError(.invalidLimits, #"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"model_scoped":null}}"#)
    }

    @Test("Fractional and whole-second ISO timestamps with zones both parse")
    func isoTimestamps() {
        #expect(ClaudeUsageParser.parseISO8601("2027-01-15T08:00:00.123Z") != nil)
        #expect(ClaudeUsageParser.parseISO8601("2027-01-15T08:00:00+02:00") != nil)
        #expect(ClaudeUsageParser.parseISO8601("2027-01-15 08:00") == nil)
    }

    @Test("rate_limits_available false: API key clears, logged out needs login, subscriber retains")
    func unavailableClassification() {
        let unavailable = #"{"subscription_type":null,"rate_limits_available":false,"rate_limits":null}"#
        expectError(.unsupportedAccount, unavailable, account: ClaudeAccountInfo(apiKeySource: "ANTHROPIC_API_KEY", apiProvider: "firstParty"))
        // Measured 2026-09-22 against Claude Code 2.1.278 with an empty config.
        expectError(.loginRequired, unavailable, account: ClaudeAccountInfo(tokenSource: "none", apiProvider: "firstParty"))
        expectError(.limitsUnavailable, #"{"subscription_type":"max","rate_limits_available":false,"rate_limits":null}"#)
        expectError(.limitsUnavailable, #"{"subscription_type":"max","rate_limits_available":true,"rate_limits":null}"#)
        expectError(.protocolFailure, #"{"subscription_type":"max","rate_limits":null}"#)
    }

    @Test("Team and Enterprise plans fail closed as isolation unavailable")
    func managedPlans() {
        expectError(.isolationUnavailable, #"{"subscription_type":"enterprise","rate_limits_available":true,"rate_limits":{}}"#)
        #expect(throws: ClaudeUsageError.isolationUnavailable) {
            try ClaudeUsageParser.classify(account: ClaudeAccountInfo(subscriptionType: "team", apiProvider: "firstParty"))
        }
    }

    @Test("Known third-party providers are unsupported; unknown providers are a protocol state")
    func providers() throws {
        #expect(throws: ClaudeUsageError.unsupportedAccount) { try ClaudeUsageParser.classify(account: ClaudeAccountInfo(apiProvider: "bedrock")) }
        #expect(throws: ClaudeUsageError.protocolFailure) { try ClaudeUsageParser.classify(account: ClaudeAccountInfo(apiProvider: "future-cloud")) }
        #expect(throws: ClaudeUsageError.unsupportedAccount) {
            try ClaudeUsageParser.classify(account: ClaudeAccountInfo(apiKeySource: "ANTHROPIC_API_KEY", apiProvider: "firstParty"))
        }
        // Real 2.1.278 initialize carries no identity or plan; that alone is not a failure.
        try ClaudeUsageParser.classify(account: ClaudeAccountInfo(tokenSource: "none", apiProvider: "firstParty"))
        try ClaudeUsageParser.classify(account: ClaudeAccountInfo())
    }

    @Test("Valid response with no windows is a successful no-limits reading")
    func noLimits() throws {
        var row = ClaudeUsageRow()
        row.apply(try parse(#"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":null,"seven_day":null,"model_scoped":[]}}"#))
        #expect(row.snapshot?.reportsNoLimits == true)
        #expect(row.failure == nil)
        #expect(!row.hasPartialStaleWindow)
    }

    @Test("Missing keys retain old windows as partial-stale; explicit null drops them")
    func topLevelRetention() throws {
        var row = ClaudeUsageRow()
        row.apply(try parse(full))
        let t1 = t0.addingTimeInterval(300)
        row.apply(try parse(#"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"seven_day":null,"model_scoped":[]}}"#, at: t1))
        #expect(row.snapshot?.fiveHour?.usedPercent == 12)
        #expect(row.snapshot?.fiveHour?.observedAt == t0)
        #expect(row.snapshot?.weekly == nil)
        #expect(row.snapshot?.models.isEmpty == true)
        #expect(row.hasPartialStaleWindow)
        #expect(row.isStale(elapsedSinceSuccess: 0))
        #expect(!row.isAccountStale(elapsedSinceSuccess: 0))
        #expect(!row.isAccountStale(elapsedSinceSuccess: 625))
        #expect(row.isAccountStale(elapsedSinceSuccess: 625.001))
    }

    @Test("Absent model_scoped after a present array keeps old models stale and applies legacy updates")
    func legacyAfterPresent() throws {
        var row = ClaudeUsageRow()
        row.apply(try parse(#"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"model_scoped":[{"display_name":"Fable","utilization":56,"resets_at":null},{"display_name":"Opus","utilization":10,"resets_at":null}]}}"#))
        let t1 = t0.addingTimeInterval(300)
        row.apply(try parse(#"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"seven_day_opus":{"utilization":20,"resets_at":null}}}"#, at: t1))
        let models = try #require(row.snapshot?.models)
        #expect(models.first { $0.id == "opus" }?.window.usedPercent == 20)
        #expect(models.first { $0.id == "opus" }?.window.observedAt == t1)
        #expect(models.first { $0.id == "fable" }?.window.observedAt == t0)
        #expect(row.hasPartialStaleWindow)

        row.apply(try parse(#"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"seven_day_opus":null}}"#, at: t1.addingTimeInterval(300)))
        #expect(row.snapshot?.models.map(\.id) == ["fable"])

        row.apply(try parse(#"{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"model_scoped":[]}}"#, at: t1.addingTimeInterval(600)))
        #expect(row.snapshot?.models.isEmpty == true)
        #expect(!row.hasPartialStaleWindow)
    }

    @Test("Failures retain the sample; only unsupported clears")
    func failureRetention() throws {
        var row = ClaudeUsageRow()
        row.apply(try parse(full))
        for error: ClaudeUsageError in [.timedOut, .methodUnavailable, .loginRequired, .limitsUnavailable, .protocolFailure, .busy, .isolationUnavailable, .configFolderMissing] {
            row.apply(error: error)
            #expect(row.snapshot?.fiveHour?.usedPercent == 12)
            #expect(row.failure == error)
            #expect(row.isStale(elapsedSinceSuccess: 0))
        }
        row.apply(error: .unsupportedAccount)
        #expect(row.snapshot == nil)
        #expect(row.lastSuccess == nil)
    }

    @Test("A changed identity shows the previous account until a second consistent read")
    func previousAccount() throws {
        var row = ClaudeUsageRow()
        row.apply(try parse(full))
        let other = ClaudeAccountInfo(email: "b@example.test", apiProvider: "firstParty")
        let fresh = #"{"subscription_type":"pro","rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":80,"resets_at":null}}}"#
        row.apply(try parse(fresh, account: other))
        #expect(row.previousAccount)
        #expect(row.snapshot?.email == "a@example.test")
        #expect(row.isStale(elapsedSinceSuccess: 0))
        row.apply(try parse(fresh, account: other))
        #expect(!row.previousAccount)
        #expect(row.snapshot?.email == "b@example.test")
        #expect(row.snapshot?.fiveHour?.usedPercent == 80)
        #expect(row.snapshot?.weekly == nil)
    }

    @Test("Losing identity does not silently merge into the known account")
    func missingIdentity() throws {
        var row = ClaudeUsageRow()
        row.apply(try parse(full))
        row.apply(try parse(full, account: ClaudeAccountInfo(apiProvider: "firstParty")))
        #expect(row.previousAccount)
        #expect(row.snapshot?.email == "a@example.test")
    }

    @Test("Freshness boundary is 625 s: exactly 625 is fresh")
    func freshnessBoundary() throws {
        var row = ClaudeUsageRow()
        row.apply(try parse(full))
        #expect(!row.isStale(elapsedSinceSuccess: 625))
        #expect(row.isStale(elapsedSinceSuccess: 625.001))
    }
}
