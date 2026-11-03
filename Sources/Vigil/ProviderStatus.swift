import Combine
import Foundation

/// The two public status pages Vigil reads (PI1). Codex accounts follow OpenAI's Codex group;
/// Claude accounts follow Anthropic's Claude Code and Claude API components.
public enum StatusProvider: String, CaseIterable, Sendable {
    case openAI = "openai"
    case anthropic

    public var company: String { self == .openAI ? "OpenAI" : "Anthropic" }
    public var product: String { self == .openAI ? "Codex" : "Claude" }
    public var pageURL: URL {
        URL(string: self == .openAI ? "https://status.openai.com" : "https://status.claude.com")!
    }
}

/// Worst-is-highest status. Only `degraded` and above count as an incident.
public enum StatusSeverity: Int, Comparable, Sendable {
    case unknown, operational, maintenance, degraded, partialOutage, majorOutage

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// A component status word (Statuspage and incident.io).
    init(componentStatus: String) {
        switch componentStatus {
        case "operational": self = .operational
        case "degraded_performance": self = .degraded
        case "partial_outage": self = .partialOutage
        case "major_outage", "full_outage": self = .majorOutage
        case "under_maintenance": self = .maintenance
        default: self = .unknown
        }
    }

    /// A Statuspage page indicator (`status.indicator`).
    init(indicator: String) {
        switch indicator {
        case "none": self = .operational
        case "minor": self = .degraded
        case "major": self = .partialOutage
        case "critical": self = .majorOutage
        case "maintenance": self = .maintenance
        default: self = .unknown
        }
    }

    public var isIncident: Bool { self >= .degraded }

    public var label: String {
        switch self {
        case .unknown: "status unknown"
        case .operational: "operational"
        case .maintenance: "under maintenance"
        case .degraded: "degraded"
        case .partialOutage: "partial outage"
        case .majorOutage: "major outage"
        }
    }
}

/// One parsed status for a provider.
public struct ProviderStatusReading: Equatable, Sendable {
    public var severity: StatusSeverity
    public var incidentName: String?
    public var incidentStart: Date?

    public init(severity: StatusSeverity, incidentName: String? = nil, incidentStart: Date? = nil) {
        self.severity = severity
        self.incidentName = incidentName
        self.incidentStart = incidentStart
    }
}

/// The reading shown and notified on, with when the incident began (the feed's start when it
/// gives one, else when Vigil first saw it).
public struct ProviderStatusSnapshot: Equatable, Sendable {
    public var reading: ProviderStatusReading
    public var since: Date?
    public var checkedAt: Date
}

// MARK: - Feeds

/// Parsers for the two feed formats. Each returns nil when the shape isn't recognised.
public enum StatusFeeds {
    public static let openAIComponentsURL = URL(string: "https://status.openai.com/proxy/status.openai.com")!
    public static let openAIOverallURL = URL(string: "https://status.openai.com/api/v2/status.json")!
    public static let anthropicSummaryURL = URL(string: "https://status.claude.com/api/v2/summary.json")!
    public static let anthropicComponentsURL = URL(string: "https://status.claude.com/api/v2/components.json")!
    /// The Claude components that matter to Claude accounts; the worse one wins.
    public static let anthropicComponents = ["Claude Code", "Claude API (api.anthropic.com)"]
    static let openAIGroup = "Codex"

    // incident.io (OpenAI)

    private struct IncidentIOFeed: Decodable {
        struct Summary: Decodable {
            struct Affected: Decodable {
                let component_id: String
                let status: String?
            }
            struct Incident: Decodable {
                let name: String?
                let affected_components: [Affected]?
                let published_at: String?
                let started_at: String?
            }
            struct Structure: Decodable {
                struct Item: Decodable {
                    struct Group: Decodable {
                        struct Child: Decodable { let component_id: String }
                        let name: String?
                        let components: [Child]?
                    }
                    let group: Group?
                }
                let items: [Item]?
            }
            let structure: Structure?
            let affected_components: [Affected]?
            let ongoing_incidents: [Incident]?
        }
        let summary: Summary?
    }

    /// The Codex group's worst component status; nil without a Codex group, so the caller can
    /// fall back to the overall indicator.
    public static func openAIComponents(_ data: Data) -> ProviderStatusReading? {
        guard let summary = (try? JSONDecoder().decode(IncidentIOFeed.self, from: data))?.summary,
              let group = summary.structure?.items?.compactMap(\.group)
                .first(where: { $0.name?.caseInsensitiveCompare(openAIGroup) == .orderedSame }),
              let children = group.components, !children.isEmpty
        else { return nil }
        let ids = Set(children.map(\.component_id))
        // Without the affected list nothing says the group is healthy.
        guard let affectedList = summary.affected_components else { return ProviderStatusReading(severity: .unknown) }
        // Components not listed as affected are operational. An affected one whose status isn't
        // recognised makes the group unknown unless another one already shows an incident.
        var severity = StatusSeverity.operational
        var unrecognised = false
        for affected in affectedList where ids.contains(affected.component_id) {
            let level = StatusSeverity(componentStatus: affected.status ?? "")
            if level == .unknown { unrecognised = true } else { severity = max(severity, level) }
        }
        if unrecognised, !severity.isIncident { severity = .unknown }
        guard severity.isIncident else { return ProviderStatusReading(severity: severity) }
        let incident = (summary.ongoing_incidents ?? []).first { incident in
            guard let affected = incident.affected_components else { return true }
            return affected.contains { ids.contains($0.component_id) }
        }
        return ProviderStatusReading(
            severity: severity, incidentName: clean(incident?.name),
            incidentStart: date(incident?.started_at ?? incident?.published_at)
        )
    }

    // Statuspage (Anthropic, and OpenAI's overall fallback)

    private struct StatuspageFeed: Decodable {
        struct Status: Decodable { let indicator: String? }
        struct Component: Decodable {
            let name: String?
            let status: String?
        }
        struct Incident: Decodable {
            struct Named: Decodable { let name: String? }
            let name: String?
            let status: String?
            let started_at: String?
            let created_at: String?
            let components: [Named]?
        }
        let status: Status?
        let components: [Component]?
        let incidents: [Incident]?
    }

    /// `status.indicator` alone, e.g. OpenAI's `api/v2/status.json`.
    public static func overall(_ data: Data) -> ProviderStatusReading? {
        guard let indicator = (try? JSONDecoder().decode(StatuspageFeed.self, from: data))?.status?.indicator else { return nil }
        return ProviderStatusReading(severity: StatusSeverity(indicator: indicator))
    }

    /// The worse of Claude Code and Claude API. Each one's status comes from `components.json`
    /// when it lists it, else from the summary; the overall indicator stands in when neither
    /// feed lists either. An incident on one wins; otherwise a missing or unrecognised one makes
    /// the reading unknown, so it can't announce a recovery. The incident name comes from the summary.
    public static func anthropic(summary: Data, components: Data?) -> ProviderStatusReading? {
        guard let feed = try? JSONDecoder().decode(StatuspageFeed.self, from: summary) else { return nil }
        let detailed = components.flatMap { try? JSONDecoder().decode(StatuspageFeed.self, from: $0) }?.components ?? []
        let levels = anthropicComponents.map { name -> StatusSeverity? in
            guard let component = detailed.first(where: { $0.name == name }) ?? feed.components?.first(where: { $0.name == name })
            else { return nil }
            return StatusSeverity(componentStatus: component.status ?? "")
        }
        let severity: StatusSeverity
        if levels.allSatisfy({ $0 == nil }) {
            guard let indicator = feed.status?.indicator else { return nil }
            severity = StatusSeverity(indicator: indicator)
        } else {
            let known = levels.compactMap { $0 }.max() ?? .unknown
            severity = known.isIncident || levels.allSatisfy({ $0 != nil && $0 != .unknown }) ? known : .unknown
        }
        guard severity.isIncident else { return ProviderStatusReading(severity: severity) }
        let open = (feed.incidents ?? []).filter { !["resolved", "postmortem"].contains($0.status ?? "") }
        let incident = open.first { incident in
            guard let named = incident.components, !named.isEmpty else { return true }
            return named.contains { anthropicComponents.contains($0.name ?? "") }
        }
        return ProviderStatusReading(
            severity: severity, incidentName: clean(incident?.name),
            incidentStart: date(incident?.started_at ?? incident?.created_at)
        )
    }

    private static func clean(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// ISO 8601 with or without fractional seconds of any length (OpenAI sends e.g. `.36Z`).
    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        if let date = (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601)) { return date }
        guard let dot = text.firstIndex(of: "."), let end = text[dot...].dropFirst().firstIndex(where: { !$0.isNumber }),
              text.index(after: dot) < end else { return nil }
        let whole = try? Date(String(text[..<dot] + text[end...]), strategy: .iso8601)
        let fraction = Double("0" + text[dot..<end]) ?? 0
        return whole?.addingTimeInterval(fraction)
    }

    // Network

    public static let timeout: TimeInterval = 10

    /// Read-only GETs: no cookies, credentials, cache or user data.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    struct BadResponse: Error {}

    static func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BadResponse() }
        return data
    }

    /// The live check: OpenAI's component feed, else its overall status; Anthropic's summary
    /// plus its component list.
    public static func fetch(_ provider: StatusProvider) async throws -> ProviderStatusReading {
        switch provider {
        case .openAI:
            if let data = try? await get(openAIComponentsURL), let reading = openAIComponents(data) { return reading }
            try Task.checkCancellation()
            guard let reading = overall(try await get(openAIOverallURL)) else { throw BadResponse() }
            return reading
        case .anthropic:
            async let components = try? get(anthropicComponentsURL)
            let summary = try await get(anthropicSummaryURL)
            guard let reading = anthropic(summary: summary, components: await components) else { throw BadResponse() }
            return reading
        }
    }
}

// MARK: - Scheduling

/// Per-provider check state, pure: every 5 minutes, 15 minutes after a failure; a failure keeps
/// the last snapshot; an older response never overwrites a newer one; a provider turned off
/// forgets everything, so turning it on again starts fresh. A status not confirmed for an hour
/// (checks keep failing, e.g. offline) ages out: shown as no reading until a check succeeds.
public struct ProviderStatusTracker: Sendable {
    public static let interval: TimeInterval = 5 * 60
    public static let backoff: TimeInterval = 15 * 60
    public static let maxAge: TimeInterval = 60 * 60

    public struct Check: Equatable, Sendable {
        public let provider: StatusProvider
        let id: Int
        let epoch: Int
        let startedAt: Date
    }

    struct Entry: Sendable {
        var snapshot: ProviderStatusSnapshot?
        var nextDue: Date?
        var inFlight: Int?
        var appliedStartedAt: Date?
    }

    public private(set) var enabled: Set<StatusProvider> = []
    private var entries: [StatusProvider: Entry] = [:]
    private var epochs: [StatusProvider: Int] = [:]
    private var nextID = 0

    public init() {}

    public func snapshot(_ provider: StatusProvider) -> ProviderStatusSnapshot? {
        enabled.contains(provider) ? entries[provider]?.snapshot : nil
    }

    /// The snapshot unless it is older than `maxAge`.
    public func snapshot(_ provider: StatusProvider, now: Date) -> ProviderStatusSnapshot? {
        snapshot(provider).flatMap { now.timeIntervalSince($0.checkedAt) > Self.maxAge ? nil : $0 }
    }

    public mutating func setEnabled(_ provider: StatusProvider, _ on: Bool) {
        guard on != enabled.contains(provider) else { return }
        if on {
            enabled.insert(provider)
        } else {
            enabled.remove(provider)
            entries[provider] = nil
            epochs[provider, default: 0] += 1
        }
    }

    /// Enabled providers with nothing in flight whose next check is due.
    public func due(now: Date) -> [StatusProvider] {
        StatusProvider.allCases.filter { provider in
            guard enabled.contains(provider) else { return false }
            let entry = entries[provider]
            return entry?.inFlight == nil && (entry?.nextDue.map { now >= $0 } ?? true)
        }
    }

    public mutating func begin(_ provider: StatusProvider, now: Date) -> Check {
        nextID += 1
        entries[provider, default: Entry()].inFlight = nextID
        return Check(provider: provider, id: nextID, epoch: epochs[provider, default: 0], startedAt: now)
    }

    /// A cancelled check: frees the slot without changing the status or the schedule.
    public mutating func abandon(_ check: Check) {
        guard entries[check.provider]?.inFlight == check.id else { return }
        entries[check.provider]?.inFlight = nil
    }

    /// Applies a finished check; `reading` nil means it failed. Returns whether it changed state.
    @discardableResult
    public mutating func finish(_ check: Check, reading: ProviderStatusReading?, now: Date) -> Bool {
        let provider = check.provider
        guard enabled.contains(provider), check.epoch == epochs[provider, default: 0], var entry = entries[provider] else { return false }
        if entry.inFlight == check.id {
            entry.inFlight = nil
            entry.nextDue = now.addingTimeInterval(reading == nil ? Self.backoff : Self.interval)
        }
        defer { entries[provider] = entry }
        guard let reading else { return false }
        if let applied = entry.appliedStartedAt, check.startedAt < applied { return false }
        entry.appliedStartedAt = check.startedAt
        // A status the feed can't establish keeps the last known one, like a failed check.
        if reading.severity == .unknown, entry.snapshot != nil { return false }
        let previous = entry.snapshot
        let since: Date? = reading.severity.isIncident
            ? reading.incidentStart.map { min($0, now) } ?? (previous?.reading.severity.isIncident == true ? previous?.since : nil) ?? now
            : nil
        entry.snapshot = ProviderStatusSnapshot(reading: reading, since: since, checkedAt: now)
        return true
    }
}

// MARK: - Notifications

/// Once per change between normal and degraded-or-worse. The first status seen after launch
/// or after a provider is turned on is silent; unknown and maintenance never change anything; a
/// failed check keeps the last snapshot and so changes nothing either. Every change counts as
/// seen whether or not the setting is on.
public struct ProviderIncidentRules: Sendable {
    /// Whether each provider was last in an incident; absent until its first known status.
    public private(set) var marks: [StatusProvider: Bool] = [:]

    public init() {}

    public mutating func evaluate(
        _ snapshots: [StatusProvider: ProviderStatusSnapshot], enabled: Set<StatusProvider>, notify: Bool
    ) -> [VigilNotification] {
        var post: [VigilNotification] = []
        for provider in StatusProvider.allCases {
            guard enabled.contains(provider) else {
                marks[provider] = nil
                continue
            }
            guard let reading = snapshots[provider]?.reading,
                  reading.severity != .unknown, reading.severity != .maintenance else { continue }
            let incident = reading.severity.isIncident
            defer { marks[provider] = incident }
            guard let was = marks[provider], was != incident, notify else { continue }
            post.append(Self.notification(provider, reading))
        }
        return post
    }

    public static func notificationID(_ provider: StatusProvider) -> String { "provider-incident.\(provider.rawValue)" }

    /// One id per provider, so the recovery banner replaces the outage one.
    static func notification(_ provider: StatusProvider, _ reading: ProviderStatusReading) -> VigilNotification {
        if reading.severity.isIncident {
            return VigilNotification(
                id: notificationID(provider),
                title: "\(provider.product): \(reading.severity.label)",
                body: reading.incidentName ?? "\(ProviderStatusText.reports(provider, reading.severity))."
            )
        }
        return VigilNotification(
            id: notificationID(provider),
            title: "\(provider.product) back to normal",
            body: "\(provider.company) reports \(provider.product) operational again."
        )
    }
}

/// Panel copy.
public enum ProviderStatusText {
    /// "OpenAI reports Codex partial outage".
    public static func reports(_ provider: StatusProvider, _ severity: StatusSeverity) -> String {
        "\(provider.company) reports \(provider.product) \(severity.label)"
    }

    /// The panel line, short enough to share a row with its button: "Codex degraded · since 07:41".
    public static func line(_ provider: StatusProvider, _ snapshot: ProviderStatusSnapshot, now: Date,
                            calendar: Calendar = .autoupdatingCurrent) -> String {
        let text = "\(provider.product) \(snapshot.reading.severity.label)"
        guard let since = snapshot.since else { return text }
        var style = Date.FormatStyle.dateTime.hour().minute()
        if !calendar.isDate(since, inSameDayAs: now) { style = style.weekday(.abbreviated) }
        style.timeZone = calendar.timeZone
        return "\(text) · since \(since.formatted(style))"
    }
}

// MARK: - Store

/// Checks the status pages while Vigil runs, for providers with at least one enabled account.
/// Without a fetch it is inert (tests and previews never touch the network).
@MainActor
public final class ProviderStatusStore: ObservableObject {
    public typealias Fetch = @Sendable (StatusProvider) async throws -> ProviderStatusReading
    public static let tickInterval: TimeInterval = 30

    @Published public private(set) var tracker = ProviderStatusTracker()
    private let fetch: Fetch?
    private let now: () -> Date
    private var timer: Timer?
    /// The running check per provider, cancelled when the provider is turned off or on stop.
    private var tasks: [StatusProvider: (check: ProviderStatusTracker.Check, task: Task<Void, Never>)] = [:]

    public init(fetch: Fetch? = nil, now: @escaping () -> Date = Date.init) {
        self.fetch = fetch
        self.now = now
    }

    /// The real status pages.
    public static func live() -> ProviderStatusStore {
        ProviderStatusStore(fetch: { try await StatusFeeds.fetch($0) })
    }

    public var enabled: Set<StatusProvider> { tracker.enabled }
    public var snapshots: [StatusProvider: ProviderStatusSnapshot] {
        let now = now()
        return Dictionary(uniqueKeysWithValues: StatusProvider.allCases.compactMap { p in tracker.snapshot(p, now: now).map { (p, $0) } })
    }

    /// The snapshot while the provider is in an incident (degraded or worse), else nil.
    public func incident(_ provider: StatusProvider) -> ProviderStatusSnapshot? {
        tracker.snapshot(provider, now: now()).flatMap { $0.reading.severity.isIncident ? $0 : nil }
    }

    public func setEnabled(_ provider: StatusProvider, _ on: Bool) {
        guard on != tracker.enabled.contains(provider) else { return }
        if !on { cancel(provider) }
        tracker.setEnabled(provider, on)
        if on, timer != nil { tick() }
    }

    public func start() {
        guard fetch != nil, timer == nil else { return }
        let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        StatusProvider.allCases.forEach(cancel)
    }

    private func cancel(_ provider: StatusProvider) {
        guard let running = tasks.removeValue(forKey: provider) else { return }
        running.task.cancel()
        tracker.abandon(running.check)
    }

    /// Starts every due check.
    public func tick() {
        guard fetch != nil else { return }
        for provider in tracker.due(now: now()) {
            let check = tracker.begin(provider, now: now())
            let task = Task { [weak self] () -> Void in await self?.run(check) }
            tasks[provider] = (check, task)
        }
    }

    /// Runs every due check one after another and waits for them (tests).
    func checkDue() async {
        guard fetch != nil else { return }
        for provider in tracker.due(now: now()) {
            await run(tracker.begin(provider, now: now()))
        }
    }

    private func run(_ check: ProviderStatusTracker.Check) async {
        guard let fetch else { return }
        let reading = try? await fetch(check.provider)
        if tasks[check.provider]?.check == check { tasks[check.provider] = nil }
        // A cancelled check was already abandoned; its answer is dropped.
        guard !Task.isCancelled else { return }
        tracker.finish(check, reading: reading, now: now())
    }
}
