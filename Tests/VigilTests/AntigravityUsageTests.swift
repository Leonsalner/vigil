import AppKit
import Darwin
import Foundation
import Testing
@testable import Vigil
@testable import VigilCLICore

private let agyDate = Date(timeIntervalSince1970: 1_800_000_000)
private func agyData() throws -> Data {
    try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/antigravity/usage.json"))
}
private func agyReading(at date: Date = agyDate) throws -> AntigravityUsageReading {
    try AntigravityUsageParser.reading(from: agyData(), receivedAt: date)
}
private func bucket(_ id: String = "gemini-5h", used: Double? = 25, at: Date = agyDate, raw: String = "5h", group: String = "Gemini") -> AntigravityBucket {
    .init(id: id, name: "Synthetic", group: group, description: "Fixture", rawWindow: raw, usedPercent: used, resetsAt: at.addingTimeInterval(7_200), observedAt: at)
}
private func envelope(bucket: String) -> Data {
    Data("{\"status\":\"SUCCESS\",\"num_turns\":0,\"conversation_id\":\"\",\"command\":{\"name\":\"usage\",\"data\":{\"groups\":[{\"name\":\"Gemini\",\"buckets\":[\(bucket)]}]}}}".utf8)
}
private final class AgyClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ContinuousClock.now
    func now() -> ContinuousClock.Instant { lock.withLock { value } }
    func advance(_ seconds: Int) { lock.withLock { value += .seconds(seconds) } }
}
private final class AgyStorage: SettingsStorage {
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

@Suite("Antigravity parser")
struct AntigravityParserTests {
    @Test func fiveBuckets() throws {
        let reading = try agyReading()
        #expect(reading.buckets.map(\.id) == ["gemini-5h", "gemini-weekly", "gemini-argon-wtu-weekly", "3p-5h", "3p-weekly"])
        #expect(reading.buckets.first?.window?.durationMinutes == 300)
        #expect(reading.buckets[1].window?.durationMinutes == 10_080)
        #expect(reading.buckets.first?.usedPercent == 25)
        #expect(reading.buckets[1].usedPercent == 40)
        #expect(reading.buckets.first?.resetsAt != nil)
        #expect(reading.buckets.filter { AntigravityVisibility().includes($0.limitGroup) }.count == 3)
        #expect(reading.buckets.allSatisfy { AntigravityVisibility(shared: true).includes($0.limitGroup) })
    }
    @Test(arguments: ["0", "1", "0.12345", "true", "\"0.5\"", "-0.1", "1.1", "null"])
    func fractions(_ value: String) throws {
        let data = envelope(bucket: "{\"id\":\"gemini-5h\",\"window\":\"5h\",\"remaining_fraction\":\(value)}")
        let item = try #require(AntigravityUsageParser.reading(from: data).buckets.first)
        let valid = ["0", "1", "0.12345"].contains(value)
        #expect((item.window != nil) == valid)
        if let fraction = Double(value), valid { #expect(item.usedPercent == 100 * (1 - fraction)) }
    }
    @Test(arguments: [":", "abc:def", "UPPER", "a/b", "", "a b"])
    func unsafeIDs(_ id: String) {
        #expect(!AntigravityBucket.validID(id))
        #expect(MenuBarLimit(rawValue: "antigravity:bucket:\(id)") == nil)
    }
    @Test(arguments: ["status", "num_turns", "conversation_id", "command"])
    func guards(_ field: String) throws {
        var root = try #require(JSONSerialization.jsonObject(with: agyData()) as? [String: Any])
        switch field {
        case "status": root[field] = "ERROR"
        case "num_turns": root[field] = 1
        case "conversation_id": root[field] = "synthetic-conversation"
        default: root[field] = ["name": "chat"]
        }
        let data = try JSONSerialization.data(withJSONObject: root)
        #expect(throws: (field == "num_turns" || field == "conversation_id") ? AntigravityUsageError.unexpectedActivity : .protocolFailure) {
            try AntigravityUsageParser.reading(from: data)
        }
    }
    @Test func unknownWindowAndReset() throws {
        let reading = try AntigravityUsageParser.reading(from: envelope(bucket: #"{"id":"future-weekly","name":"New\nquota","window":"future","remaining_fraction":0.4,"reset_time":"invalid"}"#))
        let item = try #require(reading.buckets.first)
        #expect(item.window == nil && item.durationMinutes == nil && item.usedPercent == 60)
        #expect(item.unavailableReason == "Window unknown" && item.resetsAt == nil)
        #expect(!item.name.contains("\n"))
        #expect(bucket("unknown", group: "Claude and GPT models").isShared)
    }
    @Test func duplicateAndMalformed() {
        #expect(throws: AntigravityUsageError.protocolFailure) { try AntigravityUsageParser.reading(from: envelope(bucket: #"{"id":"a"},{"id":"a"}"#)) }
        #expect(throws: AntigravityUsageError.protocolFailure) { try AntigravityUsageParser.reading(from: Data("{} {}".utf8)) }
    }
    @Test func retainOriginalAge() {
        var row = AntigravityUsageRow()
        row.apply(.init(buckets: [bucket(), bucket("gemini-weekly", raw: "weekly")], receivedAt: agyDate))
        let next = agyDate.addingTimeInterval(300)
        row.apply(.init(buckets: [bucket(used: nil, at: next)], receivedAt: next))
        #expect(row.snapshot?.buckets.count == 2)
        #expect(row.snapshot?.buckets.allSatisfy { $0.observedAt == agyDate } == true)
        row.isCached = true
        row.apply(.init(buckets: [], receivedAt: next))
        #expect(row.snapshot?.buckets.isEmpty == true)
    }
    @Test func omittedArgonDropsWhileOmittedGeminiIsRetained() {
        var row = AntigravityUsageRow()
        row.apply(.init(buckets: [bucket(), bucket("gemini-weekly", raw: "weekly"), bucket("gemini-argon-wtu-weekly", raw: "weekly")], receivedAt: agyDate))
        let next = agyDate.addingTimeInterval(300)
        row.apply(.init(buckets: [bucket(at: next)], receivedAt: next))
        #expect(row.snapshot?.buckets.map(\.id) == ["gemini-5h", "gemini-weekly"])
        #expect(row.snapshot?.buckets.last?.observedAt == agyDate)
        row.apply(.init(buckets: [bucket("gemini-argon-wtu-weekly", at: next, raw: "weekly")], receivedAt: next))
        row.apply(.init(buckets: [bucket("gemini-argon-wtu-weekly", used: nil, at: next.addingTimeInterval(300), raw: "weekly")], receivedAt: next.addingTimeInterval(300)))
        #expect(row.snapshot?.buckets.first { $0.id == "gemini-argon-wtu-weekly" }?.observedAt == next)
    }
}

@MainActor
@Suite("Antigravity integration", .serialized)
struct AntigravityIntegrationTests {
    private func wait(_ condition: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(condition())
    }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-agy-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    @Test func visibilityCacheAndOmittedNotificationBaseline() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cache")
        let cache = LastUsageCache(fileURL: url)
        let items = [bucket(), bucket("gemini-argon-x", raw: "weekly"), bucket("custom-shared", group: "Claude GPT"), bucket("other", used: nil, group: "Unknown")]
        let reading = AntigravityUsageReading(buckets: items, receivedAt: agyDate)
        cache.save(.init(receivedAt: agyDate, windows: [.init(.fiveHour, bucket().window!)], version: "test"), for: "codex")
        for group in AntigravityLimitGroup.allCases {
            cache.save(.init(reading, visibility: .init(shared: true)), for: "antigravity")
            let store = AntigravityUsageStore(clock: { .now }, probe: { reading }, lastUsage: cache)
            var policy = AntigravityVisibility(shared: true); policy[group] = false
            store.visibility = policy // No current snapshot: filter existing disk entry.
            let saved = try #require(LastUsageCache(fileURL: url).entry(for: "antigravity"))
            #expect(saved.receivedAt == agyDate && saved.antigravity?.count == 3)
            #expect(cache.entry(for: "codex")?.version == "test")
            let report = try #require(CachedLimits.report(cacheURL: url, now: agyDate, t3Instances: nil))
            let hidden = items.first { $0.limitGroup == group }!
            #expect(!CLIText.limits(report, now: agyDate, full: true).contains(hidden.label))
            #expect(!String(decoding: try JSONEncoder().encode(report), as: UTF8.self).contains(hidden.id))
        }
        cache.save(.init(reading, visibility: .init(shared: true)), for: "antigravity")
        let store = AntigravityUsageStore(clock: { .now }, wallClock: { agyDate }, probe: { .init(buckets: [], receivedAt: agyDate) }, lastUsage: cache)
        var rules = NotificationRules()
        let baseline = MenuBarAccountInput(account: .antigravity, receivedAt: agyDate, windows: items.compactMap { item in
            item.window.map { .init(kind: item.kind, name: item.label, window: $0) }
        })
        #expect(rules.evaluate(groups: [], healthy: true, accounts: [baseline], hold: .automatic, prefs: .init(), now: agyDate).post.isEmpty)
        store.visibility = .init(shared: true)
        store.setEnabled(true); store.start(scheduleTimer: false)
        defer { store.stop() }
        await wait { !store.row.isRefreshing }
        #expect(store.row.snapshot?.buckets.isEmpty == true)
        func evaluate() -> (post: [VigilNotification], remove: [String]) {
            rules.evaluate(groups: [], healthy: true, accounts: [MenuBarInputAdapter.account(store, nickname: nil)], hold: .automatic, prefs: .init(), now: agyDate, hiddenAntigravityBucketIDs: store.hiddenBucketIDs)
        }
        store.visibility = .init(gemini: false, argon: false, shared: false, other: false)
        #expect(store.hiddenBucketIDs == Set(items.map(\.id)))
        #expect(evaluate().remove.count == 3)
        store.visibility = .init(shared: true)
        store.seedForPreview(.init(buckets: items.map { bucket($0.id, used: 95, raw: $0.rawWindow, group: $0.group) }, receivedAt: agyDate))
        #expect(evaluate().post.isEmpty)
        store.clearHistory()
        #expect(store.hiddenBucketIDs.isEmpty)
    }
    @Test func clearHistoryKeepsHiddenSnapshotClassifications() throws {
        let store = AntigravityUsageStore(clock: { .now }, probe: { .init(buckets: [], receivedAt: agyDate) })
        defer { store.stop() }
        store.visibility = .init(argon: false)
        let shared = bucket("custom-shared", group: "Claude GPT")
        let argon = bucket("gemini-argon-synthetic", raw: "weekly")
        store.seedForPreview(.init(buckets: [shared, argon], receivedAt: agyDate))
        store.seedForPreview(.init(buckets: [shared], receivedAt: agyDate))
        try #require(store.hiddenBucketIDs == ["custom-shared", "gemini-argon-synthetic"])
        store.clearHistory()
        #expect(store.hiddenBucketIDs == ["custom-shared"])
    }
    @Test func freshReadDropsOmittedArgonEverywhere() async throws {
        final class Readings: @unchecked Sendable {
            private let lock = NSLock()
            private var queue: [AntigravityUsageReading]
            init(_ queue: [AntigravityUsageReading]) { self.queue = queue }
            func next() -> AntigravityUsageReading { lock.withLock { queue.count > 1 ? queue.removeFirst() : queue[0] } }
        }
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cache")
        let next = agyDate.addingTimeInterval(300)
        let readings = Readings([.init(buckets: [bucket(), bucket("gemini-weekly", raw: "weekly"), bucket("gemini-argon-wtu-weekly", raw: "weekly")], receivedAt: agyDate),
                                 .init(buckets: [bucket(at: next)], receivedAt: next)])
        let clock = AgyClock()
        let store = AntigravityUsageStore(clock: clock.now, wallClock: { next }, probe: { readings.next() }, lastUsage: LastUsageCache(fileURL: url))
        store.setEnabled(true); store.start(scheduleTimer: false)
        defer { store.stop() }
        await wait { !store.row.isRefreshing && store.row.snapshot != nil }
        #expect(store.visibleBuckets.map(\.id) == ["gemini-5h", "gemini-weekly", "gemini-argon-wtu-weekly"])
        clock.advance(15)
        #expect(store.requestRefresh())
        await wait { !store.row.isRefreshing && store.row.snapshot?.receivedAt == next }
        #expect(store.row.snapshot?.buckets.map(\.id) == ["gemini-5h", "gemini-weekly"])
        #expect(MenuBarInputAdapter.account(store, nickname: nil).windows.map(\.kind) == [.bucket("gemini-5h"), .bucket("gemini-weekly")])
        let saved = try #require(LastUsageCache(fileURL: url).entry(for: "antigravity"))
        #expect(saved.antigravity?.map(\.id) == ["gemini-5h", "gemini-weekly"])
        let report = try #require(CachedLimits.report(cacheURL: url, now: next, t3Instances: nil))
        #expect(!String(decoding: try JSONEncoder().encode(report), as: UTF8.self).contains("argon"))
    }
    @Test func hiddenRetainedBucketDoesNotMarkCLILimitsCached() async throws {
        let clock = AgyClock()
        let start = clock.now()
        let next = agyDate.addingTimeInterval(300)
        let store = AntigravityUsageStore(clock: clock.now, probe: {
            if clock.now() == start {
                return .init(buckets: [bucket(), bucket("3p-5h")], receivedAt: agyDate)
            }
            return .init(buckets: [bucket(at: next)], receivedAt: next)
        })
        let codex = CodexUsageStore(clock: clock.now, wallClock: { next }, probe: { _ in throw CodexUsageError.timedOut })
        let service = CLIService(threads: nil, codex: codex, claude: [], antigravity: store, accountFolders: { [:] },
                                 t3SettingsURL: URL(fileURLWithPath: "/nonexistent/settings.json"), now: { next })
        store.setEnabled(true)
        store.start(scheduleTimer: false)
        defer { store.stop() }
        await wait { !store.row.isRefreshing && store.row.snapshot?.receivedAt == agyDate }
        clock.advance(15)
        try #require(store.requestRefresh())
        await wait { !store.row.isRefreshing && store.row.snapshot?.receivedAt == next }

        let hidden = try #require(service.limits().accounts.first { $0.id == "antigravity" })
        #expect(hidden.windows.compactMap(\.bucketID) == ["gemini-5h"])
        #expect(hidden.status == .fresh)

        store.visibility = .init(shared: true)
        let shown = try #require(service.limits().accounts.first { $0.id == "antigravity" })
        #expect(shown.windows.compactMap(\.bucketID) == ["gemini-5h", "3p-5h"])
        #expect(shown.status == .cached)
    }
    @Test func firstEnableDefaultSkipsUnreportedArgon() {
        let fixture = ClarityFixture(); defer { fixture.stop(); fixture.settings.antigravityStore.stop() }
        let settings = SettingsStore(storage: AgyStorage(), threadStore: fixture.threads, codexStore: fixture.codex, claudeStore: fixture.claude, antigravityStore: AntigravityUsageStore(clock: { .now }, probe: { .init(buckets: [], receivedAt: agyDate) }))
        defer { settings.antigravityStore.stop() }
        settings.antigravityShowGeminiBuckets = false
        settings.antigravityShowArgonBuckets = true
        settings.antigravityEnabled = true
        #expect(settings.menuBarLimits.keys.filter { $0.account == .antigravity } == [MenuBarLimit(.antigravity, .highest)])
    }
    @Test func firstVisibleSelectionAndSavedRules() {
        for (policy, expected) in [(AntigravityVisibility(gemini: false), "highest"), (.init(gemini: false, argon: false, shared: true), "3p-5h"), (.init(gemini: false, argon: false, other: false), "highest")] {
            let fixture = ClarityFixture(); defer { fixture.stop(); fixture.settings.antigravityStore.stop() }
            let settings = SettingsStore(storage: AgyStorage(), threadStore: fixture.threads, codexStore: fixture.codex, claudeStore: fixture.claude, antigravityStore: AntigravityUsageStore(clock: { .now }, probe: { .init(buckets: [], receivedAt: agyDate) }))
            defer { settings.antigravityStore.stop() }
            settings.antigravityShowGeminiBuckets = policy.gemini
            settings.antigravityShowArgonBuckets = policy.argon
            settings.antigravityShowSharedBuckets = policy.shared
            settings.antigravityShowOtherBuckets = policy.other
            settings.antigravityEnabled = true
            #expect(settings.menuBarLimits.keys.contains { $0.account == .antigravity && $0.rawValue.contains(expected) })
            let list = MenuBarLimitList(settings: settings, claude: fixture.claude, claude2: settings.claude2Store, antigravity: settings.antigravityStore)
            #expect(!list.additions(for: .antigravity).contains { $0.rawValue.contains("gemini-5h") })
            let limit = MenuBarLimit(.antigravity, .window(.bucket("gemini-5h")))
            settings.menuBarLimits[limit] = .atLeast75
            #expect(!settings.menuBarPreferences.limits.keys.contains(limit))
            #expect(list.detail(for: limit) == "Hidden in Accounts")
            settings.antigravityShowGeminiBuckets = true
            #expect(settings.menuBarPreferences.limits[limit] == .atLeast75)
            let unknown = MenuBarLimit(.antigravity, .window(.bucket("unreported-other")))
            settings.menuBarLimits.updateValue(nil, forKey: unknown)
            #expect(!settings.menuBarPreferences.limits.keys.contains(unknown))
            #expect(list.detail(for: unknown) == "Not reported now")
            settings.antigravityEnabled = false
            settings.antigravityEnabled = true
            #expect(settings.menuBarLimits[limit] == .atLeast75)
        }
    }
    @Test func labelTableAndCachedParity() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cache")
        let cases: [(String, String, String, String, String, String)] = [
            ("gemini-5h", "Ignored", "", "", "weekly", "Gemini · weekly"),
            ("gemini-argon-new", "Ignored", "", "", "5h", "Argon · 5 hours"),
            ("custom", "Ignored", "GPT", "", "weekly", "Claude & GPT · weekly"),
            ("future", "\n  ", " Group\t name ", "", "5h", "Group name · 5 hours"),
            ("future", "", "", "", "future", "future · Window unknown"),
            ("gemini-weekly", "", "", "", "unknown", "Gemini · Window unknown"),
            ("future", "Long\n name", "", "ARGON", "weekly", "Argon · weekly")]
        for (id, name, group, description, raw, expected) in cases {
            let item = AntigravityBucket(id: id, name: name, group: group, description: description, rawWindow: raw, usedPercent: 25, resetsAt: agyDate.addingTimeInterval(3600), observedAt: agyDate)
            #expect(item.label == expected)
            LastUsageCache(fileURL: url).save(.init(.init(buckets: [item], receivedAt: agyDate), visibility: .init(shared: true)), for: "antigravity")
            let report = try #require(CachedLimits.report(cacheURL: url, now: agyDate, t3Instances: nil)?.accounts.first { $0.id == "antigravity" })
            #expect((report.windows.first?.displayName ?? report.unavailableBuckets?.first?.displayName) == item.label)
        }
        #expect(AntigravityBucketPresentation.sanitize(String(repeating: "x", count: 100)).count == 40)
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var accounts = json["accounts"] as! [String: [String: Any]]
        var entry = accounts["antigravity"]!
        var buckets = entry["antigravity"] as! [[String: Any]]
        buckets[0].removeValue(forKey: "description"); entry["antigravity"] = buckets; accounts["antigravity"] = entry; json["accounts"] = accounts
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        #expect(CachedLimits.report(cacheURL: url, now: agyDate, t3Instances: nil) != nil)
    }
    @Test func cacheRoundTripAndOldReader() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cache.json")
        let cache = LastUsageCache(fileURL: url)
        let reading = try agyReading()
        cache.save(.init(reading, visibility: .init()), for: "antigravity")
        let saved = try #require(LastUsageCache(fileURL: url).entry(for: "antigravity"))
        #expect(saved.windows.isEmpty && saved.antigravity?.count == 3)
        #expect(saved.live(at: agyDate)?.antigravity == saved.antigravity)
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("3p-"))
        let report = try #require(CachedLimits.report(cacheURL: url, now: agyDate, t3Instances: nil))
        let account = try #require(report.accounts.first { $0.id == "antigravity" })
        #expect(account.provider == "antigravity" && account.windows.count == 3)
        #expect(account.windows.first?.displayName == reading.buckets.first?.label)
        #expect(account.windows.allSatisfy { $0.model == nil })
        struct OldWindow: Decodable { enum Kind: String, Decodable { case fiveHour, weekly, model }; let kind: Kind }
        struct OldEntry: Decodable { let windows: [OldWindow] }
        struct OldFile: Decodable { let accounts: [String: OldEntry] }
        #expect(try JSONDecoder().decode(OldFile.self, from: Data(contentsOf: url)).accounts["antigravity"]?.windows.isEmpty == true)
    }
    @Test(arguments: ["future", "5h"])
    func unavailableCacheExpiresAtReportedReset(_ rawWindow: String) throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cache")
        let item = bucket("future", used: rawWindow == "future" ? 25 : nil, raw: rawWindow)
        let cache = LastUsageCache(fileURL: url)
        cache.save(.init(.init(buckets: [item], receivedAt: agyDate), visibility: .init()), for: "antigravity")
        let entry = try #require(LastUsageCache(fileURL: url).entry(for: "antigravity"))
        let reset = try #require(item.resetsAt)
        let justBeforeReset = reset.addingTimeInterval(-1)
        #expect(entry.live(at: justBeforeReset)?.antigravity == [item])
        let report = try #require(CachedLimits.report(cacheURL: url, now: justBeforeReset, t3Instances: nil))
        let account = try #require(report.accounts.first { $0.id == "antigravity" })
        #expect(account.unavailableBuckets?.first?.reason == (rawWindow == "future" ? "Window unknown" : "Invalid quota data"))
        #expect(entry.live(at: reset) == nil)
        #expect(CachedLimits.report(cacheURL: url, now: reset, t3Instances: nil) == nil)
    }
    @Test func readoutMarkersSourceMigrationAndLogo() throws {
        let store = AntigravityUsageStore(clock: { .now }, probe: { try agyReading() })
        store.setEnabled(true); store.seedForPreview(try agyReading())
        let account = MenuBarInputAdapter.account(store, nickname: nil)
        let five = MenuBarLimit(.antigravity, .window(.bucket("gemini-5h")))
        #expect(MenuBarLimit(rawValue: five.rawValue) == five)
        var prefs = MenuBarPreferences(mode: .usage, limits: [five: nil], fiveHourMarker: true)
        let absent = MenuBarAccountInput(account: .codex, availability: .notSetUp)
        var input = MenuBarInput(aggregate: .idle, counts: AttentionCounts([]), codex: absent, codex2: .init(account: .codex2, availability: .notSetUp), claude: .init(account: .claude, availability: .notSetUp), antigravity: account, preferences: prefs, now: agyDate)
        var output = MenuBarReadoutFormatter.resolve(input)
        #expect(!output.tooltip.contains("not reported"), Comment(rawValue: output.tooltip))
        #expect(output.tooltip.contains("\nAntigravity · Gemini 5h "), Comment(rawValue: output.tooltip))
        #expect(account.source == "agy /usage" && !output.tooltip.contains("Codex app-server"))
        let slot = try #require(output.slots.first)
        #expect(MenuBarImageRenderer.labelWidth(slot, .plainText) > 20)
        // Highest used uses a duration marker instead of a named bucket field.
        prefs.limits = [.init(.antigravity, .highest): nil]
        input.preferences = prefs
        input.antigravity.windows = [account.windows.first!]
        output = MenuBarReadoutFormatter.resolve(input)
        #expect(output.slots.first?.markKind == .fiveHour)
        #expect(output.limitMarker(for: output.slots[0]) == .fiveHour)
        #expect(MenuBarLimit.migrate(["tightest"]) == MenuBarLimit.allHighest)
        #expect(Set(MenuBarLimit.allHighest.keys.map(\.account)) == [.codex, .codex2, .claude, .claude2])
        #expect(!ProviderArtwork.antigravityColor.isTemplate && ProviderArtwork.antigravity.isTemplate)
        #expect(ProviderArtwork.antigravityColor.tiffRepresentation != nil)
    }
    @Test func earlyRetryClearsChildExit() async throws {
        let clock = AgyClock()
        let started = clock.now()
        let store = AntigravityUsageStore(clock: clock.now, probe: {
            if clock.now() == started { throw AntigravityUsageError.childExited }
            return try agyReading()
        })
        store.setEnabled(true); store.start(scheduleTimer: false)
        defer { store.stop() }
        await wait { !store.row.isRefreshing }
        try #require(store.row.failure == .childExited)

        clock.advance(59)
        store.refreshIfDue()
        #expect(!store.row.isRefreshing)
        clock.advance(1)
        store.refreshIfDue()
        try #require(store.row.isRefreshing)
        await wait { !store.row.isRefreshing }
        #expect(store.row.failure == nil && store.row.snapshot != nil)
    }

    @Test func earlyRetryWaitsForNormalCadenceAfterSecondExit() async throws {
        let clock = AgyClock()
        let store = AntigravityUsageStore(clock: clock.now, probe: { throw AntigravityUsageError.childExited })
        store.setEnabled(true); store.start(scheduleTimer: false)
        defer { store.stop() }
        await wait { !store.row.isRefreshing }

        clock.advance(60)
        store.refreshIfDue()
        try #require(store.row.isRefreshing)
        await wait { !store.row.isRefreshing }
        try #require(store.row.failure == .childExited)

        clock.advance(60)
        store.refreshIfDue()
        #expect(!store.row.isRefreshing)
        clock.advance(239)
        store.refreshIfDue()
        #expect(!store.row.isRefreshing)
        clock.advance(1)
        store.refreshIfDue()
        #expect(store.row.isRefreshing)
        await wait { !store.row.isRefreshing }
    }

    @Test func earlyRetrySkipsTimeout() async throws {
        let clock = AgyClock()
        let store = AntigravityUsageStore(clock: clock.now, probe: { throw AntigravityUsageError.timedOut })
        store.setEnabled(true); store.start(scheduleTimer: false)
        defer { store.stop() }
        await wait { !store.row.isRefreshing }
        try #require(store.row.failure == .timedOut)

        clock.advance(60)
        store.refreshIfDue()
        #expect(!store.row.isRefreshing)
        clock.advance(240)
        store.refreshIfDue()
        #expect(store.row.isRefreshing)
        await wait { !store.row.isRefreshing }
    }

    @Test func earlyRetryRearmsAfterSuccessAndManualExit() async throws {
        let clock = AgyClock()
        let started = clock.now()
        let store = AntigravityUsageStore(clock: clock.now, probe: {
            let elapsed = started.duration(to: clock.now())
            if elapsed == .zero || elapsed == .seconds(75) { throw AntigravityUsageError.childExited }
            return try agyReading()
        })
        store.setEnabled(true); store.start(scheduleTimer: false)
        defer { store.stop() }
        await wait { !store.row.isRefreshing }

        clock.advance(60)
        store.refreshIfDue()
        try #require(store.row.isRefreshing)
        await wait { !store.row.isRefreshing }
        try #require(store.row.failure == nil && store.row.snapshot != nil)

        clock.advance(15)
        try #require(store.refresh())
        await wait { !store.row.isRefreshing }
        try #require(store.row.failure == .childExited)
        clock.advance(60)
        store.refreshIfDue()
        try #require(store.row.isRefreshing)
        await wait { !store.row.isRefreshing }
        #expect(store.row.failure == nil)
    }

    @Test func earlyRetryLeavesUnexpectedActivityPaused() async throws {
        let clock = AgyClock()
        let store = AntigravityUsageStore(clock: clock.now, probe: { throw AntigravityUsageError.unexpectedActivity })
        store.setEnabled(true); store.start(scheduleTimer: false)
        defer { store.stop() }
        await wait { !store.row.isRefreshing }
        try #require(store.isPausedAfterActivity)

        clock.advance(60)
        store.refreshIfDue()
        #expect(!store.row.isRefreshing && store.isPausedAfterActivity)
        clock.advance(240)
        store.refreshIfDue()
        #expect(!store.row.isRefreshing && store.isPausedAfterActivity)
    }

    @Test func cooldownPauseAndDisable() async throws {
        let clock = AgyClock()
        let store = AntigravityUsageStore(clock: clock.now, probe: { throw AntigravityUsageError.unexpectedActivity })
        #expect(!store.isEnabled)
        store.start(scheduleTimer: false); #expect(!store.row.isRefreshing)
        store.setEnabled(true); store.start(scheduleTimer: false)
        await wait { !store.row.isRefreshing }
        #expect(store.isPausedAfterActivity && !store.requestRefresh())
        clock.advance(15)
        #expect(!store.requestRefresh() && store.refresh())
        await wait { !store.row.isRefreshing }
        store.setEnabled(false)
        #expect(store.row.snapshot == nil && !store.isPausedAfterActivity && !store.canRefresh)
    }
    @Test func storeCacheVisibilityAndHistoryIsolation() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let usage = UsageHistory(directory: dir.appendingPathComponent("lh"), now: { agyDate })
        let forecaster = QuotaForecaster(usage: usage, now: { agyDate })
        let history = QuotaHistory(fileURL: dir.appendingPathComponent("pf"), now: { agyDate }, usage: usage, forecaster: forecaster)
        let otherKey = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)
        history.record(bucket().window!, for: otherKey)
        let cacheURL = dir.appendingPathComponent("cache")
        let clock = AgyClock()
        let store = AntigravityUsageStore(clock: clock.now, wallClock: { agyDate }, probe: { try agyReading() }, history: history, lastUsage: LastUsageCache(fileURL: cacheURL))
        store.setEnabled(true); store.start(scheduleTimer: false)
        await wait { !store.row.isRefreshing }
        #expect(store.visibleBuckets.count == 3)
        #expect(usage.keys.filter { $0.provider == "antigravity" }.count == 5)
        #expect(LastUsageCache(fileURL: cacheURL).entry(for: "antigravity")?.antigravity?.count == 3)
        store.visibility.shared = true
        #expect(store.visibleBuckets.count == 5)
        // Showing restores the in-memory reading immediately.
        #expect(LastUsageCache(fileURL: cacheURL).entry(for: "antigravity")?.antigravity?.count == 5)
        clock.advance(15)
        #expect(store.requestRefresh())
        await wait { !store.row.isRefreshing }
        #expect(LastUsageCache(fileURL: cacheURL).entry(for: "antigravity")?.antigravity?.count == 5)
        store.visibility.shared = false
        #expect(LastUsageCache(fileURL: cacheURL).entry(for: "antigravity")?.antigravity?.count == 3)
        store.clearHistory()
        #expect(!usage.keys.contains { $0.provider == "antigravity" })
        #expect(usage.keys.contains(otherKey) && !history.samples(for: otherKey).isEmpty)
        #expect(history.samples(for: bucket().key).isEmpty)
        store.stop()
    }
    @Test func notificationHideShowResetsBaseline() {
        var rules = NotificationRules()
        let shared = bucket("3p-5h", used: 95)
        var account = MenuBarAccountInput(account: .antigravity, receivedAt: agyDate, windows: [.init(kind: shared.kind, name: shared.label, window: shared.window!)])
        func evaluate(_ input: MenuBarAccountInput, hidden: Set<String> = []) -> (post: [VigilNotification], remove: [String]) {
            rules.evaluate(groups: [], healthy: true, accounts: [input], hold: .automatic, prefs: .init(), now: agyDate, hiddenAntigravityBucketIDs: hidden)
        }
        #expect(evaluate(account).post.isEmpty)
        account.windows = []
        #expect(evaluate(account, hidden: ["3p-5h"]).remove.contains("usage-high.antigravity:bucket:3p-5h"))
        account.windows = [.init(kind: shared.kind, name: shared.label, window: shared.window!)]
        #expect(evaluate(account).post.isEmpty)

        // A Gemini bucket missing for one reading keeps its mark: no banner removed, none re-posted.
        let gemini = bucket("gemini-5h", used: 95)
        account.windows = [.init(kind: gemini.kind, name: gemini.label, window: gemini.window!)]
        _ = evaluate(account)
        account.windows = []
        #expect(!evaluate(account).remove.contains("usage-high.antigravity:bucket:gemini-5h"))
        account.windows = [.init(kind: gemini.kind, name: gemini.label, window: gemini.window!)]
        #expect(evaluate(account).post.isEmpty)
    }
    @Test func settingsDefaultsEnableAndCLI() async throws {
        let storage = AgyStorage()
        let threads = ThreadStore(database: T3Database(databasePath: "/dev/null/agy-test"), powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })), batteryMonitor: BatteryMonitor(reader: { nil }))
        let codex = CodexUsageStore(clock: { .now }, wallClock: { agyDate }, probe: { _ in throw CodexUsageError.timedOut }, homeCheck: { _ in false })
        let claude = ClaudeUsageStore(clock: { .now }, probe: { throw ClaudeUsageError.timedOut })
        let agy = AntigravityUsageStore(clock: { .now }, probe: { try agyReading() })
        let settings = SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude, antigravityStore: agy)
        #expect(!settings.antigravityEnabled && !settings.antigravityShowSharedBuckets && settings.allAccountsOff)
        settings.antigravityEnabled = true
        defer { agy.stop(); threads.stop() }
        await wait { !agy.row.isRefreshing }
        let five = MenuBarLimit(.antigravity, .window(.bucket("gemini-5h")))
        #expect(settings.menuBarLimits.keys.contains(five) && !settings.allAccountsOff)
        #expect(storage.values["accountDefaultsVersion"] as? Int == 2)
        #expect(SettingsStore.Key.all.contains("antigravityEnabled"))
        let service = CLIService(threads: nil, codex: codex, claude: [claude], antigravity: agy, accountFolders: { [:] }, t3SettingsURL: URL(fileURLWithPath: "/dev/null/settings"), now: { agyDate })
        let report = service.limits()
        let antigravity = report.accounts.first { $0.id == "antigravity" }
        #expect(antigravity?.provider == "antigravity" && antigravity?.windows.count == 3)
        #expect(antigravity?.t3Instances == nil)
        #expect(CLIAccounts.matching("antigravity") == ["antigravity"])
        #expect(CLIAccounts.provider(of: "unknown") == "unknown")
        let text = CLIText.limits(report, now: agyDate, full: true)
        #expect(text.contains("Gemini · 5 hours") && !text.contains("3p-") && !text.contains("Claude & GPT"))
        let shared = MenuBarLimit(.antigravity, .window(.bucket("3p-5h")))
        settings.toggle(shared)
        #expect(!settings.menuBarPreferences.limits.keys.contains(shared))
        settings.antigravityShowSharedBuckets = true
        #expect(settings.menuBarPreferences.limits.keys.contains(shared))
        #expect(service.limits().accounts.first { $0.id == "antigravity" }?.windows.count == 5)
        #expect(service.refresh(account: "antigravity").skipped.first?.reason == "cooldown")
        let reset = await service.respond(CLIRequest(.reset, account: "antigravity"))
        #expect(reset.error != nil)
    }
}

private final class AgyCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var count: Int { lock.withLock { stored } }
    func record() { lock.withLock { stored += 1 } }
}
private actor AgyGate {
    var pending: CheckedContinuation<AntigravityUsageReading, Never>?
    func read() async -> AntigravityUsageReading { await withCheckedContinuation { pending = $0 } }
    func isWaiting() -> Bool { pending != nil }
    func finish() { pending?.resume(returning: .init(buckets: [bucket()], receivedAt: agyDate)); pending = nil }
}
@MainActor
@Suite("Antigravity scheduler boundaries", .serialized)
struct AntigravitySchedulerTests {
    @Test func cadenceWakeAndCooldown() async throws {
        let clock = AgyClock(), counter = AgyCounter()
        let store = AntigravityUsageStore(clock: clock.now, probe: { counter.record(); return try agyReading() })
        store.setEnabled(true); store.start(scheduleTimer: false)
        defer { store.stop() }
        // Each wait gets its own deadline, so a slow first probe under load can't starve the later ones.
        func settle() async {
            let end = ContinuousClock.now + .seconds(30)
            while store.row.isRefreshing, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(1)) }
        }
        await settle()
        #expect(counter.count == 1)
        clock.advance(299); store.refreshIfDue(); #expect(counter.count == 1 && !store.row.isRefreshing)
        clock.advance(1); store.handleWake(); #expect(store.row.isRefreshing && !store.requestRefresh())
        await settle()
        #expect(counter.count == 2)
        clock.advance(14); #expect(!store.requestRefresh())
        clock.advance(1); #expect(store.requestRefresh() && !store.requestRefresh())
        await settle()
        #expect(counter.count == 3)
        store.cadence = 900; clock.advance(300); store.handleWake()
        #expect(!store.row.isRefreshing && counter.count == 3)
    }
    @Test func clearRejectsLateSample() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-agy-late-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let history = QuotaHistory(fileURL: root.appendingPathComponent("history"), now: { agyDate })
        let gate = AgyGate()
        let store = AntigravityUsageStore(clock: { .now }, probe: { await gate.read() }, history: history)
        store.setEnabled(true); store.start(scheduleTimer: false)
        let end = ContinuousClock.now + .seconds(10)
        while !(await gate.isWaiting()), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(await gate.isWaiting())
        store.clearHistory()
        await gate.finish()
        // The in-flight probe is not killed: it still updates the row, but never history.
        let done = ContinuousClock.now + .seconds(10)
        while store.row.isRefreshing, ContinuousClock.now < done { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(store.row.snapshot != nil && history.samples(for: bucket().key).isEmpty)
        store.setEnabled(false)
        #expect(!store.row.isRefreshing)
    }
    @Test func activityStillPausesWithMissingFields() throws {
        #expect(throws: AntigravityUsageError.unexpectedActivity) { try AntigravityUsageParser.reading(from: Data(#"{"num_turns":1}"#.utf8)) }
        #expect(throws: AntigravityUsageError.unexpectedActivity) { try AntigravityUsageParser.reading(from: Data(#"{"conversation_id":"synthetic"}"#.utf8)) }
    }
}

@Suite("Antigravity grouping")
struct AntigravityGroupingTests {
    @Test func classifierPrecedence() {
        let cases: [(String, String, String, String, AntigravityLimitGroup)] = [
            ("gemini-argon-x", "Argon", "Claude GPT", "", .shared),
            ("3p-5h", "Argon", "Gemini", "", .shared),
            ("gemini-argon-x", "", "Gemini", "", .argon),
            ("custom", "ARGON", "Gemini", "", .argon),
            ("custom", "", "Gemini", "Argon quota", .argon),
            ("gemini-future", "", "", "GPT description", .gemini),
            ("custom", "", "GEMINI", "", .gemini),
            ("custom", "", "", "GPT description", .other)
        ]
        for (id, name, group, description, expected) in cases {
            #expect(AntigravityBucketPresentation.group(id: id, name: name, groupName: group, description: description) == expected)
        }
    }
    @Test func switchVisibilityAndMissingCopy() {
        let policy = AntigravityVisibility()
        #expect(policy.gemini && policy.argon && !policy.shared && policy.other)
        let missing = AntigravityGroupSwitch.options(buckets: [], visibility: policy, hasReadSinceLaunch: false)
        #expect(missing.map(\.group) == [.gemini, .shared])
        #expect(missing.map(\.status) == ["Not reported", "Hidden; not read since launch"])
        let other = bucket("custom", group: "Unknown")
        let options = AntigravityGroupSwitch.options(buckets: [other], visibility: .init(other: false), hasReadSinceLaunch: true)
        #expect(options.last?.group == .other && options.last?.status == nil)
        #expect(options.first?.status == "Not reported")
    }
    @Test func argonSwitchOnlyWhileReported() {
        let absent = AntigravityGroupSwitch.options(buckets: [bucket(), bucket("3p-5h", group: "Claude GPT")], visibility: .init(), hasReadSinceLaunch: true)
        #expect(absent.map(\.group) == [.gemini, .shared])
        let present = AntigravityGroupSwitch.options(buckets: [bucket("gemini-argon-wtu-weekly", raw: "weekly")], visibility: .init(argon: false), hasReadSinceLaunch: true)
        #expect(present.map(\.group) == [.gemini, .argon, .shared])
        #expect(present.map(\.status) == ["Not reported", nil, "Not reported"])
    }
}

@MainActor
@Suite("Antigravity settings redraw", .serialized)
struct AntigravityRedrawTests {
    @Test func eachVisibilityPublisherRedrawsAndPersists() async throws {
        let fixture = ClarityFixture(); defer { fixture.stop() }
        let storage = AgyStorage()
        storage.values["antigravityShowSharedBuckets"] = true
        let reading = AntigravityUsageReading(buckets: [bucket(), bucket("gemini-argon-x", raw: "weekly"), bucket("custom-shared", group: "GPT"), bucket("other", group: "Unknown")], receivedAt: agyDate)
        let store = AntigravityUsageStore(clock: { .now }, probe: { reading })
        let settings = SettingsStore(storage: storage, threadStore: fixture.threads, codexStore: fixture.codex, claudeStore: fixture.claude, antigravityStore: store)
        #expect(settings.antigravityShowSharedBuckets)
        settings.antigravityEnabled = true
        defer { store.stop() }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
            try #require(condition())
        }
        try await waitUntil { !store.row.isRefreshing }
        settings.menuBarMode = .usage
        settings.menuBarLimits = Dictionary(uniqueKeysWithValues: reading.buckets.map { (MenuBarLimit(.antigravity, .window($0.kind)), nil as MenuBarShowUsage?) })
        let presenter = MenuBarPresenter(threads: fixture.threads, codex: fixture.codex, claude: fixture.claude, settings: settings, now: { agyDate }, scheduleTick: false)
        presenter.start()
        defer { presenter.stop() }
        var changes = 0
        presenter.onChange = { _ in changes += 1 }
        for (index, keyPath) in [\SettingsStore.antigravityShowGeminiBuckets, \.antigravityShowArgonBuckets, \.antigravityShowSharedBuckets, \.antigravityShowOtherBuckets].enumerated() {
            settings[keyPath: keyPath] = false
            try await waitUntil { changes >= index + 1 }
            #expect(changes == index + 1)
            #expect(presenter.presentation.slots.count == 3 - index)
        }
        #expect(settings.menuBarLimits.count == 4)
        let reloaded = SettingsStore(storage: storage, threadStore: fixture.threads, codexStore: fixture.codex, claudeStore: fixture.claude, antigravityStore: store)
        #expect(!reloaded.antigravityShowGeminiBuckets && !reloaded.antigravityShowArgonBuckets && !reloaded.antigravityShowSharedBuckets && !reloaded.antigravityShowOtherBuckets)
        for key in ["antigravityShowGeminiBuckets", "antigravityShowArgonBuckets", "antigravityShowSharedBuckets", "antigravityShowOtherBuckets"] {
            #expect(SettingsStore.Key.all.contains(key))
            #expect(storage.values[key] as? Bool == false)
        }
    }
}
