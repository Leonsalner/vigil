import Foundation
import Testing
@testable import Vigil

private func huntFeed(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: object)
}

@Suite("B52 provider status adversarial checks")
struct BugHuntProviderStatusTests {
    @Test("An unknown or missing Claude Code status cannot announce recovery", arguments: ["new_status", "", nil] as [String?])
    func anthropicFalseRecovery(_ raw: String?) throws {
        var code = ["name": "Claude Code"]
        code["status"] = raw
        let summary = try huntFeed(["components": [
            code,
            ["name": "Claude API (api.anthropic.com)", "status": "operational"],
        ]])
        let reading = try #require(StatusFeeds.anthropic(summary: summary, components: nil))
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        var tracker = ProviderStatusTracker()
        tracker.setEnabled(.anthropic, true)
        tracker.finish(tracker.begin(.anthropic, now: time), reading: .init(severity: .partialOutage), now: time)
        var rules = ProviderIncidentRules()
        _ = rules.evaluate([.anthropic: try #require(tracker.snapshot(.anthropic))], enabled: [.anthropic], notify: true)
        tracker.finish(tracker.begin(.anthropic, now: time + 300), reading: reading, now: time + 300)
        let notifications = rules.evaluate([.anthropic: try #require(tracker.snapshot(.anthropic))], enabled: [.anthropic], notify: true)
        #expect(reading.severity == .unknown)
        #expect(tracker.snapshot(.anthropic)?.reading.severity == .partialOutage)
        #expect(notifications.isEmpty)
    }

    @Test("A partial component response must not erase a known Claude Code outage")
    func partialComponentsOverrideSummary() throws {
        let summary = try huntFeed(["components": [
            ["name": "Claude Code", "status": "major_outage"],
            ["name": "Claude API (api.anthropic.com)", "status": "operational"],
        ], "status": ["indicator": "major"]])
        let partial = try huntFeed(["components": [["name": "Claude API (api.anthropic.com)", "status": "operational"]]])
        #expect(StatusFeeds.anthropic(summary: summary, components: partial)?.severity == .majorOutage)
        // Claude Code listed in neither feed: an operational Claude API alone can't say Claude is fine.
        let apiOnly = try huntFeed(["components": [["name": "Claude API (api.anthropic.com)", "status": "operational"]]])
        #expect(StatusFeeds.anthropic(summary: apiOnly, components: partial)?.severity == .unknown)
        #expect(StatusFeeds.anthropic(summary: apiOnly, components: nil)?.severity == .unknown)
    }

    @Test("An established incident dominates unknown components")
    func knownIncidentDominatesUnknown() throws {
        let summary = try huntFeed(["components": [
            ["name": "Claude Code", "status": "new_status"],
            ["name": "Claude API (api.anthropic.com)", "status": "partial_outage"],
        ]])
        #expect(StatusFeeds.anthropic(summary: summary, components: nil)?.severity == .partialOutage)
    }

    @Test("Malformed optional component feed falls back to the summary")
    func malformedComponentsFallback() throws {
        let summary = try huntFeed(["components": [["name": "Claude Code", "status": "degraded_performance"]]])
        #expect(StatusFeeds.anthropic(summary: summary, components: Data("{broken".utf8))?.severity == .degraded)
        #expect(StatusFeeds.anthropic(summary: Data("null".utf8), components: summary) == nil)
        #expect(StatusFeeds.overall(Data(#"{"status":{"indicator":false}}"#.utf8)) == nil)
    }

    @Test("An unknown reading retains the prior incident's observation time")
    func unknownKeepsObservationTime() {
        var tracker = ProviderStatusTracker()
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        tracker.setEnabled(.openAI, true)
        tracker.finish(tracker.begin(.openAI, now: time), reading: .init(severity: .degraded), now: time)
        tracker.finish(tracker.begin(.openAI, now: time + 300), reading: .init(severity: .unknown), now: time + 301)
        #expect(tracker.snapshot(.openAI)?.checkedAt == time)
        #expect(tracker.snapshot(.openAI)?.since == time)
    }

    @Test("An incident start in the future is shown as now, not a later time")
    func futureIncidentStartIsClamped() {
        var tracker = ProviderStatusTracker()
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        tracker.setEnabled(.openAI, true)
        tracker.finish(tracker.begin(.openAI, now: time), reading: .init(severity: .degraded, incidentStart: time + 3_600), now: time)
        #expect(tracker.snapshot(.openAI)?.since == time)
        tracker.finish(tracker.begin(.openAI, now: time + 300), reading: .init(severity: .degraded, incidentStart: time - 60), now: time + 300)
        #expect(tracker.snapshot(.openAI)?.since == time - 60)
    }

    @Test("Network configuration has finite resource timeout and no cookie, cache or credential stores")
    func networkConfiguration() {
        let configuration = StatusFeeds.session.configuration
        #expect(configuration.timeoutIntervalForRequest == 10)
        #expect(configuration.timeoutIntervalForResource == 10)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.urlCache == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }
}
