import Foundation
import SwiftUI
import Testing
@testable import Vigil

/// Real captures from 2026-10-28 (all operational), in `Tests/Fixtures/provider-status`.
private func fixture(_ name: String) throws -> Data {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/provider-status/\(name)")
    return try Data(contentsOf: url)
}

private func json(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func data(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: object)
}

/// The Codex group's component ids from the real capture.
private func codexIDs(_ proxy: [String: Any]) throws -> [String] {
    let summary = try #require(proxy["summary"] as? [String: Any])
    let items = try #require((summary["structure"] as? [String: Any])?["items"] as? [[String: Any]])
    let group = try #require(items.compactMap { $0["group"] as? [String: Any] }.first { $0["name"] as? String == "Codex" })
    return try #require(group["components"] as? [[String: Any]]).compactMap { $0["component_id"] as? String }
}

/// The real OpenAI capture with affected components and incidents spliced in.
private func openAI(affected: [(String, String)], incidents: [[String: Any]] = []) throws -> Data {
    var proxy = try json(try fixture("openai-proxy.json"))
    var summary = try #require(proxy["summary"] as? [String: Any])
    summary["affected_components"] = affected.map { ["component_id": $0.0, "status": $0.1] }
    summary["ongoing_incidents"] = incidents
    proxy["summary"] = summary
    return try data(proxy)
}

/// The real Claude capture with component statuses and incidents changed.
private func claude(_ statuses: [String: String], incidents: [[String: Any]] = [], in name: String) throws -> Data {
    var feed = try json(try fixture(name))
    let components = try #require(feed["components"] as? [[String: Any]])
    feed["components"] = components.map { component in
        var component = component
        if let status = statuses[component["name"] as? String ?? ""] { component["status"] = status }
        return component
    }
    if name == "claude-summary.json" { feed["incidents"] = incidents }
    return try data(feed)
}

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func snapshot(_ severity: StatusSeverity, name: String? = nil) -> ProviderStatusSnapshot {
    ProviderStatusSnapshot(reading: ProviderStatusReading(severity: severity, incidentName: name), since: nil, checkedAt: t0)
}

@Suite("Provider status feeds")
struct ProviderStatusFeedTests {
    @Test("The real operational captures parse as operational")
    func realCaptures() throws {
        let proxy = try fixture("openai-proxy.json"), status = try fixture("openai-status.json")
        let summary = try fixture("claude-summary.json"), components = try fixture("claude-components.json")
        #expect(StatusFeeds.openAIComponents(proxy) == ProviderStatusReading(severity: .operational))
        #expect(StatusFeeds.overall(status) == ProviderStatusReading(severity: .operational))
        #expect(StatusFeeds.anthropic(summary: summary, components: components) == ProviderStatusReading(severity: .operational))
        let ids = try codexIDs(try json(try fixture("openai-proxy.json")))
        #expect(ids.count == 4)
    }

    @Test("OpenAI: the Codex group's worst component wins; other groups and their incidents don't count")
    func openAICodexGroup() throws {
        let ids = try codexIDs(try json(try fixture("openai-proxy.json")))
        let chat = "01JMXBRMFE6N2NNT7DG6XZQ6PW"
        let incidents: [[String: Any]] = [
            ["name": "Chat Completions errors", "affected_components": [["component_id": chat]], "published_at": "2026-10-28T06:00:00Z"],
            ["name": "Elevated Codex errors", "affected_components": [["component_id": ids[1]]], "published_at": "2026-10-28T07:41:00.123Z"],
        ]
        let reading = try #require(StatusFeeds.openAIComponents(
            try openAI(affected: [(ids[0], "degraded_performance"), (ids[1], "partial_outage"), (chat, "full_outage")], incidents: incidents)
        ))
        #expect(reading.severity == .partialOutage)
        #expect(reading.incidentName == "Elevated Codex errors")
        #expect(reading.incidentStart == StatusFeeds.date("2026-10-28T07:41:00.123Z"))
        #expect(reading.incidentStart != nil)

        let elsewhere = try #require(StatusFeeds.openAIComponents(try openAI(affected: [(chat, "full_outage")], incidents: [incidents[0]])))
        #expect(elsewhere == ProviderStatusReading(severity: .operational))

        let full = try #require(StatusFeeds.openAIComponents(try openAI(affected: [(ids[2], "full_outage")])))
        #expect(full == ProviderStatusReading(severity: .majorOutage))
    }

    @Test("OpenAI: no Codex group falls back to the overall indicator")
    func openAIFallback() throws {
        var proxy = try json(try fixture("openai-proxy.json"))
        var summary = try #require(proxy["summary"] as? [String: Any])
        summary["structure"] = ["items": [] as [Any]]
        proxy["summary"] = summary
        let noGroup = try data(proxy)
        #expect(StatusFeeds.openAIComponents(noGroup) == nil)
        #expect(StatusFeeds.openAIComponents(Data("not json".utf8)) == nil)
        var status = try json(try fixture("openai-status.json"))
        status["status"] = ["indicator": "major", "description": "Partial System Outage"]
        let major = try data(status)
        #expect(StatusFeeds.overall(major) == ProviderStatusReading(severity: .partialOutage))
        #expect(StatusFeeds.overall(Data("{}".utf8)) == nil)
    }

    @Test("Anthropic: the worse of Claude Code and Claude API; other components don't count")
    func anthropicComponents() throws {
        let incidents: [[String: Any]] = [
            ["name": "claude.ai login issues", "status": "investigating", "started_at": "2026-10-28T06:00:00.000Z",
             "components": [["name": "claude.ai"]]],
            ["name": "Old Claude Code issue", "status": "resolved", "components": [["name": "Claude Code"]]],
            ["name": "Elevated errors on Claude Code", "status": "identified", "started_at": "2026-10-28T07:41:00.000Z",
             "created_at": "2026-10-28T07:45:00.000Z", "components": [["name": "Claude Code"]]],
        ]
        let summary = try claude([:], incidents: incidents, in: "claude-summary.json")
        let components = try claude(["Claude Code": "degraded_performance", "Claude API (api.anthropic.com)": "major_outage",
                                     "claude.ai": "under_maintenance"], in: "claude-components.json")
        let reading = try #require(StatusFeeds.anthropic(summary: summary, components: components))
        #expect(reading.severity == .majorOutage)
        #expect(reading.incidentName == "Elevated errors on Claude Code")
        #expect(reading.incidentStart == StatusFeeds.date("2026-10-28T07:41:00.000Z"))

        // components.json missing: the summary's own component list is used.
        let fromSummary = try claude(["Claude Code": "degraded_performance"], incidents: incidents, in: "claude-summary.json")
        #expect(StatusFeeds.anthropic(summary: fromSummary, components: nil)?.severity == .degraded)

        // Only claude.ai down: Claude accounts stay operational.
        let other = try claude(["claude.ai": "major_outage"], in: "claude-components.json")
        #expect(StatusFeeds.anthropic(summary: summary, components: other) == ProviderStatusReading(severity: .operational))
    }

    @Test("Anthropic: without either watched component the overall indicator stands in")
    func anthropicOverall() throws {
        var feed = try json(try fixture("claude-summary.json"))
        feed["components"] = [] as [Any]
        feed["status"] = ["indicator": "minor", "description": "Minor Service Outage"]
        let minor = try data(feed)
        #expect(StatusFeeds.anthropic(summary: minor, components: nil)?.severity == .degraded)
        #expect(StatusFeeds.anthropic(summary: Data("[]".utf8), components: nil) == nil)
    }

    @Test("Severity words and indicators map to the documented levels; unknown words are unknown")
    func severityMapping() {
        let words: [String: StatusSeverity] = [
            "operational": .operational, "degraded_performance": .degraded, "partial_outage": .partialOutage,
            "major_outage": .majorOutage, "full_outage": .majorOutage, "under_maintenance": .maintenance, "something_new": .unknown,
        ]
        for (word, severity) in words { #expect(StatusSeverity(componentStatus: word) == severity) }
        let indicators: [String: StatusSeverity] = [
            "none": .operational, "minor": .degraded, "major": .partialOutage, "critical": .majorOutage,
            "maintenance": .maintenance, "": .unknown,
        ]
        for (indicator, severity) in indicators { #expect(StatusSeverity(indicator: indicator) == severity) }
        let incidents = [StatusSeverity.degraded, .partialOutage, .majorOutage].map(\.isIncident)
        let quiet = [StatusSeverity.unknown, .operational, .maintenance].map(\.isIncident)
        #expect(incidents == [true, true, true])
        #expect(quiet == [false, false, false])
        #expect(StatusSeverity.partialOutage.label == "partial outage")
    }

    @Test("Panel and refresh-line copy")
    func copy() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        #expect(ProviderStatusText.reports(.openAI, .partialOutage) == "OpenAI reports Codex partial outage")
        #expect(ProviderStatusText.reports(.anthropic, .degraded) == "Anthropic reports Claude degraded")
        let since = Date(timeIntervalSince1970: 1_800_000_000) // Fri 2027-01-15 08:00 UTC
        let shot = ProviderStatusSnapshot(reading: .init(severity: .degraded), since: since, checkedAt: since)
        let today = ProviderStatusText.line(.openAI, shot, now: since.addingTimeInterval(600), calendar: calendar)
        #expect(today.hasPrefix("Codex degraded · since "))
        #expect(today.contains("00"))
        let later = ProviderStatusText.line(.openAI, shot, now: since.addingTimeInterval(2 * 86_400), calendar: calendar)
        #expect(later.count > today.count)
        let noSince = ProviderStatusSnapshot(reading: .init(severity: .majorOutage), since: nil, checkedAt: since)
        #expect(ProviderStatusText.line(.anthropic, noSince, now: since) == "Claude major outage")
    }
}

@Suite("Provider status checks")
struct ProviderStatusTrackerTests {
    @Test("Due at once, never twice in flight, then every 5 minutes; 15 minutes after a failure that keeps the last state")
    func cadence() {
        var tracker = ProviderStatusTracker()
        #expect(tracker.due(now: t0).isEmpty)
        tracker.setEnabled(.openAI, true)
        #expect(tracker.due(now: t0) == [.openAI])
        let first = tracker.begin(.openAI, now: t0)
        #expect(tracker.due(now: t0).isEmpty)
        tracker.finish(first, reading: .init(severity: .degraded), now: t0)
        #expect(tracker.snapshot(.openAI)?.reading.severity == .degraded)
        #expect(tracker.due(now: t0 + 299).isEmpty)
        #expect(tracker.due(now: t0 + 300) == [.openAI])

        let failed = tracker.begin(.openAI, now: t0 + 300)
        let appliedFailure = tracker.finish(failed, reading: nil, now: t0 + 300)
        #expect(!appliedFailure)
        #expect(tracker.snapshot(.openAI)?.reading.severity == .degraded)
        #expect(tracker.due(now: t0 + 300 + 899).isEmpty)
        #expect(tracker.due(now: t0 + 300 + 900) == [.openAI])

        let recovered = tracker.begin(.openAI, now: t0 + 1200)
        tracker.finish(recovered, reading: .init(severity: .operational), now: t0 + 1200)
        #expect(tracker.due(now: t0 + 1499).isEmpty)
        #expect(tracker.due(now: t0 + 1500) == [.openAI])
    }

    @Test("An older response never overwrites a newer one")
    func staleResponse() {
        var tracker = ProviderStatusTracker()
        tracker.setEnabled(.anthropic, true)
        let older = tracker.begin(.anthropic, now: t0)
        let newer = tracker.begin(.anthropic, now: t0 + 10)
        let appliedNewer = tracker.finish(newer, reading: .init(severity: .operational), now: t0 + 11)
        let appliedOlder = tracker.finish(older, reading: .init(severity: .majorOutage), now: t0 + 12)
        #expect(appliedNewer)
        #expect(!appliedOlder)
        #expect(tracker.snapshot(.anthropic)?.reading.severity == .operational)
        #expect(tracker.snapshot(.anthropic)?.checkedAt == t0 + 11)
    }

    @Test("Turning a provider off forgets it and drops its in-flight answer")
    func disable() {
        var tracker = ProviderStatusTracker()
        tracker.setEnabled(.openAI, true)
        tracker.finish(tracker.begin(.openAI, now: t0), reading: .init(severity: .degraded), now: t0)
        let pending = tracker.begin(.openAI, now: t0 + 300)
        tracker.setEnabled(.openAI, false)
        #expect(tracker.snapshot(.openAI) == nil)
        #expect(tracker.due(now: t0 + 1000).isEmpty)
        tracker.setEnabled(.openAI, true)
        let appliedPending = tracker.finish(pending, reading: .init(severity: .majorOutage), now: t0 + 301)
        #expect(!appliedPending)
        #expect(tracker.snapshot(.openAI) == nil)
        #expect(tracker.due(now: t0 + 301) == [.openAI])
    }

    @Test("Since: the feed's start, else first seen; kept through the incident, cleared on recovery")
    func since() {
        var tracker = ProviderStatusTracker()
        tracker.setEnabled(.openAI, true)
        func check(_ reading: ProviderStatusReading, at time: Date) {
            tracker.finish(tracker.begin(.openAI, now: time), reading: reading, now: time)
        }
        check(.init(severity: .operational), at: t0)
        #expect(tracker.snapshot(.openAI)?.since == nil)
        check(.init(severity: .degraded), at: t0 + 300)
        #expect(tracker.snapshot(.openAI)?.since == t0 + 300)
        check(.init(severity: .partialOutage), at: t0 + 600)
        #expect(tracker.snapshot(.openAI)?.since == t0 + 300)
        check(.init(severity: .partialOutage, incidentStart: t0 + 100), at: t0 + 900)
        #expect(tracker.snapshot(.openAI)?.since == t0 + 100)
        check(.init(severity: .operational), at: t0 + 1200)
        #expect(tracker.snapshot(.openAI)?.since == nil)
    }
}

/// Wraps the rules so `#expect` sees a plain call rather than a mutating one.
private final class Rules {
    var rules = ProviderIncidentRules()
    var marks: [StatusProvider: Bool] { rules.marks }
    func evaluate(_ snapshots: [StatusProvider: ProviderStatusSnapshot], enabled: Set<StatusProvider>, notify: Bool) -> [VigilNotification] {
        rules.evaluate(snapshots, enabled: enabled, notify: notify)
    }
}

@Suite("Provider incident notifications")
struct ProviderIncidentRulesTests {
    let both: Set<StatusProvider> = [.openAI, .anthropic]

    @Test("First status is silent; down and recovery notify once each with the documented copy")
    func transitions() {
        let rules = Rules()
        #expect(rules.evaluate([.openAI: snapshot(.degraded)], enabled: both, notify: true).isEmpty)
        #expect(rules.evaluate([.openAI: snapshot(.operational)], enabled: both, notify: true) == [
            VigilNotification(id: "provider-incident.openai", title: "Codex back to normal", body: "OpenAI reports Codex operational again."),
        ])
        #expect(rules.evaluate([.openAI: snapshot(.partialOutage)], enabled: both, notify: true) == [
            VigilNotification(id: "provider-incident.openai", title: "Codex: partial outage", body: "OpenAI reports Codex partial outage."),
        ])
        // Same incident, worse severity: no repeat.
        #expect(rules.evaluate([.openAI: snapshot(.majorOutage)], enabled: both, notify: true).isEmpty)
        #expect(rules.evaluate([.openAI: snapshot(.operational)], enabled: both, notify: true).count == 1)
        #expect(rules.evaluate([.openAI: snapshot(.operational)], enabled: both, notify: true).isEmpty)

        _ = rules.evaluate([.anthropic: snapshot(.operational)], enabled: both, notify: true)
        #expect(rules.evaluate([.anthropic: snapshot(.majorOutage, name: "Elevated errors on Claude Code")], enabled: both, notify: true) == [
            VigilNotification(id: "provider-incident.anthropic", title: "Claude: major outage", body: "Elevated errors on Claude Code"),
        ])
        #expect(rules.evaluate([.anthropic: snapshot(.operational)], enabled: both, notify: true) == [
            VigilNotification(id: "provider-incident.anthropic", title: "Claude back to normal", body: "Anthropic reports Claude operational again."),
        ])
    }

    @Test("Unknown and maintenance never notify or change the last state")
    func unknownAndMaintenance() {
        let rules = Rules()
        #expect(rules.evaluate([.openAI: snapshot(.maintenance)], enabled: both, notify: true).isEmpty)
        #expect(rules.marks[.openAI] == nil)
        #expect(rules.evaluate([.openAI: snapshot(.operational)], enabled: both, notify: true).isEmpty)
        #expect(rules.evaluate([.openAI: snapshot(.maintenance)], enabled: both, notify: true).isEmpty)
        #expect(rules.evaluate([.openAI: snapshot(.unknown)], enabled: both, notify: true).isEmpty)
        #expect(rules.evaluate([.openAI: snapshot(.operational)], enabled: both, notify: true).isEmpty)
        #expect(rules.evaluate([.openAI: snapshot(.degraded)], enabled: both, notify: true).count == 1)
        #expect(rules.evaluate([.openAI: snapshot(.maintenance)], enabled: both, notify: true).isEmpty)
        #expect(rules.evaluate([.openAI: snapshot(.degraded)], enabled: both, notify: true).isEmpty)
        // A failed check keeps the snapshot, so a missing one changes nothing either.
        #expect(rules.evaluate([:], enabled: both, notify: true).isEmpty)
        #expect(rules.marks[.openAI] == true)
    }

    @Test("Setting off: changes count as seen and are never sent later")
    func settingOff() {
        let rules = Rules()
        _ = rules.evaluate([.openAI: snapshot(.operational)], enabled: both, notify: false)
        #expect(rules.evaluate([.openAI: snapshot(.degraded)], enabled: both, notify: false).isEmpty)
        #expect(rules.evaluate([.openAI: snapshot(.degraded)], enabled: both, notify: true).isEmpty)
    }

    @Test("A provider turned off forgets its state, so its next first status is silent")
    func disabled() {
        let rules = Rules()
        _ = rules.evaluate([.openAI: snapshot(.operational)], enabled: both, notify: true)
        #expect(rules.evaluate([.openAI: snapshot(.degraded)], enabled: [.anthropic], notify: true).isEmpty)
        #expect(rules.marks[.openAI] == nil)
        #expect(rules.evaluate([.openAI: snapshot(.degraded)], enabled: both, notify: true).isEmpty)
    }
}

/// A fake status feed for the store.
private actor FeedStub {
    var readings: [StatusProvider: ProviderStatusReading] = [:]
    var calls: [StatusProvider] = []
    func set(_ provider: StatusProvider, _ reading: ProviderStatusReading?) { readings[provider] = reading }
    func read(_ provider: StatusProvider) throws -> ProviderStatusReading {
        calls.append(provider)
        guard let reading = readings[provider] else { throw URLError(.notConnectedToInternet) }
        return reading
    }
}

@MainActor
private final class StubClock {
    var date = t0
}

@MainActor
private final class RecordingClient: NotificationClient {
    var onClick: ((String?) -> Void)?
    var permission: NotificationPermission
    var posted: [VigilNotification] = []
    var removed: [String] = []
    var authorizationRequests = 0
    init(_ permission: NotificationPermission) { self.permission = permission }
    func post(_ notification: VigilNotification) { posted.append(notification) }
    func removeDelivered(_ ids: [String]) { removed += ids }
    func status() async -> NotificationPermission { permission }
    func requestAuthorization() async { authorizationRequests += 1 }
}

@MainActor
@Suite("Provider status delivery")
struct ProviderStatusDeliveryTests {
    @MainActor
    private struct Rig {
        let f: ClarityFixture
        let stub: FeedStub
        let clock: StubClock
        let store: ProviderStatusStore
        let settings: SettingsStore
        let client: RecordingClient
        let access: NotificationAccess
        let presentation: PanelPresentation
        let notifier: Notifier

        func step(_ seconds: TimeInterval = 300) async {
            clock.date += seconds
            await store.checkDue()
            notifier.update()
        }
    }

    private func rig(_ permission: NotificationPermission = .allowed, storage: ClarityStorage = ClarityStorage.upgraded()) async -> Rig {
        let f = ClarityFixture()
        let stub = FeedStub()
        let clock = StubClock()
        let store = ProviderStatusStore(fetch: { try await stub.read($0) }, now: { clock.date })
        let settings = SettingsStore(storage: storage, threadStore: f.threads, codexStore: f.codex, claudeStore: f.claude, providerStatus: store)
        let client = RecordingClient(permission)
        let access = NotificationAccess(client: client, observesActivation: false)
        await access.refreshNow()
        let presentation = PanelPresentation()
        let notifier = Notifier(threads: f.threads, codex: f.codex, claude: f.claude, settings: settings, presentation: presentation,
                                access: access, client: client, now: { clock.date }, scheduleTick: false)
        return Rig(f: f, stub: stub, clock: clock, store: store, settings: settings, client: client, access: access,
                   presentation: presentation, notifier: notifier)
    }

    @Test("Checks only providers with an enabled account; the first check is silent; a down then a recovery post")
    func delivers() async {
        let r = await rig()
        defer { r.f.stop() }
        #expect(r.store.enabled == [.openAI, .anthropic])
        r.settings.claudeEnabled = false
        #expect(r.store.enabled == [.openAI])
        await r.stub.set(.openAI, .init(severity: .degraded))
        await r.step(0)
        #expect(await r.stub.calls == [.openAI])
        #expect(r.client.posted.isEmpty)
        #expect(r.store.incident(.openAI)?.since == t0)
        await r.stub.set(.openAI, .init(severity: .operational))
        await r.step()
        #expect(r.client.posted.map(\.title) == ["Codex back to normal"])
        await r.stub.set(.openAI, .init(severity: .partialOutage))
        await r.step()
        #expect(r.client.posted.map(\.title) == ["Codex back to normal", "Codex: partial outage"])
        // A failed check keeps the outage and backs off to 15 minutes.
        await r.stub.set(.openAI, nil)
        await r.step()
        #expect(r.store.incident(.openAI)?.reading.severity == .partialOutage)
        let calls = await r.stub.calls.count
        await r.step()
        #expect(await r.stub.calls.count == calls)
        await r.step(600)
        #expect(await r.stub.calls.count == calls + 1)
        #expect(r.client.posted.count == 2)
        #expect(r.client.authorizationRequests == 0)
    }

    @Test("An incident unconfirmed for an hour ages out silently; the next successful check shows as normal")
    func agesOut() async {
        let r = await rig()
        defer { r.f.stop() }
        r.settings.claudeEnabled = false
        await r.stub.set(.openAI, .init(severity: .operational))
        await r.step(0)
        await r.stub.set(.openAI, .init(severity: .majorOutage))
        await r.step()
        #expect(r.client.posted.map(\.title) == ["Codex: major outage"])
        // Offline: checks fail every 15 minutes; the outage stays for an hour, then clears.
        await r.stub.set(.openAI, nil)
        for _ in 0..<4 { await r.step(900) }
        #expect(r.store.incident(.openAI) != nil)
        await r.step(900)
        #expect(r.store.incident(.openAI) == nil)
        #expect(r.store.snapshots[.openAI] == nil)
        #expect(r.client.posted.count == 1)
        // Back online: the check's result shows and notifies as usual.
        await r.stub.set(.openAI, .init(severity: .degraded))
        await r.step(900)
        #expect(r.store.incident(.openAI)?.reading.severity == .degraded)
        #expect(r.client.posted.count == 1)
        await r.stub.set(.openAI, .init(severity: .operational))
        await r.step()
        #expect(r.client.posted.map(\.title) == ["Codex: major outage", "Codex back to normal"])
    }

    @Test("Panel open, permission not allowed, or the setting off: seen, never sent later")
    func gated() async {
        for gate in ["panel", "permission", "setting"] {
            let r = await rig(gate == "permission" ? .notAllowedYet : .allowed)
            defer { r.f.stop() }
            await r.stub.set(.anthropic, .init(severity: .operational))
            await r.step(0)
            if gate == "panel" { r.presentation.isShown = true }
            if gate == "setting" { r.settings.notifyProviderIncident = false }
            await r.stub.set(.anthropic, .init(severity: .majorOutage))
            await r.step()
            #expect(r.client.posted.isEmpty, "\(gate)")
            r.presentation.isShown = false
            r.settings.notifyProviderIncident = true
            r.client.permission = .allowed
            await r.access.refreshNow()
            await r.step()
            #expect(r.client.posted.isEmpty, "\(gate)")
            #expect(r.client.authorizationRequests == 0)
        }
    }

    @Test("A resolved incident's banner is removed, or replaced by the recovery banner when that posts")
    func resolvedRemoved() async {
        let r = await rig()
        defer { r.f.stop() }
        await r.stub.set(.openAI, .init(severity: .operational))
        await r.step(0)
        await r.stub.set(.openAI, .init(severity: .degraded))
        await r.step()
        #expect(r.client.posted.map(\.id) == ["provider-incident.openai"])
        await r.stub.set(.openAI, .init(severity: .operational))
        await r.step()
        // The recovery banner has the same id, so it replaces the outage one.
        #expect(r.client.posted.map(\.title).last == "Codex back to normal")
        #expect(r.client.removed.isEmpty)

        await r.stub.set(.openAI, .init(severity: .majorOutage))
        await r.step()
        r.presentation.isShown = true
        await r.stub.set(.openAI, .init(severity: .operational))
        await r.step()
        #expect(r.client.posted.count == 3)
        #expect(r.client.removed == ["provider-incident.openai"])
        await r.step()
        #expect(r.client.removed == ["provider-incident.openai"])
    }

    @Test("The setting defaults on, is stored, and the panel line renders under each provider")
    func settingAndPanel() async throws {
        let storage = ClarityStorage.upgraded()
        let r = await rig(storage: storage)
        defer { r.f.stop() }
        #expect(r.settings.notifyProviderIncident)
        #expect(storage.values["notifyProviderIncident"] == nil)
        r.settings.notifyProviderIncident = false
        #expect(storage.values["notifyProviderIncident"] as? Bool == false)
        await r.f.read()
        await r.stub.set(.openAI, .init(severity: .degraded))
        await r.stub.set(.anthropic, .init(severity: .partialOutage, incidentName: "Elevated errors"))
        await r.step(0)
        #expect(r.store.incident(.openAI) != nil && r.store.incident(.anthropic) != nil)
        for dark in [false, true] {
            let section = UsageSection(codex: r.f.codex, claude: r.f.claude, claude2: r.settings.claude2Store, modelLimits: .hidden,
                                       providerStatus: r.store)
                .content(reduceMotion: true)
                .frame(width: 348).padding(16)
                .background(dark ? Color(white: 0.12) : Color.white)
                .environment(\.colorScheme, dark ? .dark : .light)
            _ = try clarityPNG(section, "provider-incident-\(dark)", scale: 2)
        }
    }
}

@Suite("Provider status review fixes")
struct ProviderStatusReviewFixTests {
    @Test("OpenAI: an unrecognised Codex status or a missing affected list is unknown, never operational")
    func openAIUnknown() throws {
        let ids = try codexIDs(try json(try fixture("openai-proxy.json")))
        let odd = try openAI(affected: [(ids[0], "something_new")])
        #expect(StatusFeeds.openAIComponents(odd)?.severity == .unknown)
        let missingStatus = try openAI(affected: [(ids[0], "")])
        #expect(StatusFeeds.openAIComponents(missingStatus)?.severity == .unknown)
        let mixed = try openAI(affected: [(ids[0], "something_new"), (ids[1], "partial_outage")])
        #expect(StatusFeeds.openAIComponents(mixed)?.severity == .partialOutage)
        var proxy = try json(try fixture("openai-proxy.json"))
        var summary = try #require(proxy["summary"] as? [String: Any])
        summary.removeValue(forKey: "affected_components")
        proxy["summary"] = summary
        let noList = try data(proxy)
        #expect(StatusFeeds.openAIComponents(noList)?.severity == .unknown)
    }

    @Test("Parser to notification: an unknown feed during an incident keeps the outage and sends no recovery")
    func noFalseRecovery() throws {
        let ids = try codexIDs(try json(try fixture("openai-proxy.json")))
        var proxy = try json(try fixture("openai-proxy.json"))
        var summary = try #require(proxy["summary"] as? [String: Any])
        summary.removeValue(forKey: "affected_components")
        proxy["summary"] = summary
        let feeds = [
            try fixture("openai-proxy.json"),
            try openAI(affected: [(ids[1], "partial_outage")]),
            try openAI(affected: [(ids[1], "something_new")]),
            try data(proxy),
        ]
        var tracker = ProviderStatusTracker()
        tracker.setEnabled(.openAI, true)
        let rules = Rules()
        var posted: [String] = []
        for (index, feed) in feeds.enumerated() {
            let time = t0 + Double(index) * 300
            let reading = try #require(StatusFeeds.openAIComponents(feed))
            tracker.finish(tracker.begin(.openAI, now: time), reading: reading, now: time)
            let snapshots = tracker.snapshot(.openAI).map { [StatusProvider.openAI: $0] } ?? [:]
            posted += rules.evaluate(snapshots, enabled: [.openAI], notify: true).map(\.title)
        }
        #expect(posted == ["Codex: partial outage"])
        #expect(tracker.snapshot(.openAI)?.reading.severity == .partialOutage)
        #expect(tracker.snapshot(.openAI)?.since == t0 + 300)
    }

    @Test("Dates with a two-digit fraction parse")
    func shortFraction() throws {
        let whole = try #require(StatusFeeds.date("2026-10-16T16:20:06Z"))
        let short = try #require(StatusFeeds.date("2026-10-16T16:20:06.36Z"))
        #expect(abs(short.timeIntervalSince(whole) - 0.36) < 0.001)
        #expect(StatusFeeds.date("2026-10-16T16:20:06.5+00:00") != nil)
        #expect(StatusFeeds.date("not a date") == nil)
    }

    @Test("The Status page button's tooltip carries the incident name; the row's carries the full title")
    func buttonHelp() {
        let named = ProviderStatusSnapshot(reading: .init(severity: .degraded, incidentName: "Elevated errors"), since: nil, checkedAt: t0)
        #expect(ProviderIncidentLine.buttonHelp(.openAI, named) == "Elevated errors · Open status.openai.com")
        #expect(ProviderIncidentLine.buttonHelp(.anthropic, snapshot(.degraded)) == "Open status.claude.com")
        let long = String(repeating: "Elevated error rates on some requests ", count: 6)
        #expect(ProviderIncidentLine.rowHelp(.openAI, snapshot(.majorOutage, name: long), now: t0) == long)
        #expect(ProviderIncidentLine.rowHelp(.anthropic, snapshot(.degraded), now: t0) == "Claude degraded")
    }
}

/// A fetch that stays suspended until opened, counting starts, overlaps and cancellations.
private actor Gate {
    var started = 0, active = 0, maxActive = 0, cancelled = 0
    var answer: ProviderStatusReading?
    func open(_ reading: ProviderStatusReading) { answer = reading }
    func enter() { started += 1; active += 1; maxActive = max(maxActive, active) }
    func leave(cancelled wasCancelled: Bool) { active -= 1; if wasCancelled { cancelled += 1 } }

    nonisolated func fetch() async throws -> ProviderStatusReading {
        await enter()
        do {
            while true {
                if let answer = await answer { await leave(cancelled: false); return answer }
                try await Task.sleep(for: .milliseconds(5))
            }
        } catch {
            await leave(cancelled: true)
            throw error
        }
    }
}

@MainActor
private func waitUntil(_ condition: () async -> Bool) async {
    for _ in 0..<400 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
@Suite("Provider status cancellation")
struct ProviderStatusCancellationTests {
    @Test("Turning a provider off cancels its running check; on again starts one check, never two at once")
    func disableReenable() async {
        let gate = Gate()
        let store = ProviderStatusStore(fetch: { _ in try await gate.fetch() }, now: { t0 })
        defer { store.stop() }
        store.setEnabled(.openAI, true)
        store.tick()
        await waitUntil { await gate.started == 1 }
        store.setEnabled(.openAI, false)
        await waitUntil { await gate.cancelled == 1 }
        #expect(await gate.cancelled == 1)
        store.setEnabled(.openAI, true)
        store.tick()
        store.tick()
        await waitUntil { await gate.started == 2 }
        await gate.open(.init(severity: .degraded))
        await waitUntil { store.incident(.openAI) != nil }
        #expect(store.incident(.openAI)?.reading.severity == .degraded)
        #expect(await gate.started == 2)
        #expect(await gate.maxActive == 1)
    }

    @Test("Stop cancels a running check; its answer is dropped and the next start checks again")
    func stopBeforeCompletion() async {
        let gate = Gate()
        let store = ProviderStatusStore(fetch: { _ in try await gate.fetch() }, now: { t0 })
        defer { store.stop() }
        store.setEnabled(.anthropic, true)
        store.tick()
        await waitUntil { await gate.started == 1 }
        store.stop()
        await waitUntil { await gate.cancelled == 1 }
        #expect(await gate.cancelled == 1)
        await gate.open(.init(severity: .majorOutage))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(store.tracker.snapshot(.anthropic) == nil)
        #expect(store.tracker.due(now: t0) == [.anthropic])
        store.tick()
        await waitUntil { store.incident(.anthropic) != nil }
        #expect(store.incident(.anthropic)?.reading.severity == .majorOutage)
    }
}
