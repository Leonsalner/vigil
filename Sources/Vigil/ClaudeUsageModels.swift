import Foundation

public struct ClaudeModelWindow: Equatable, Sendable, Identifiable {
    public let id: String
    public let displayName: String
    public let window: UsageWindow
}

/// The `account` object from Claude Code's `initialize` response. Only these fields are read.
public struct ClaudeAccountInfo: Equatable, Sendable {
    public var email: String?
    public var organization: String?
    public var subscriptionType: String?
    public var tokenSource: String?
    public var apiKeySource: String?
    public var apiProvider: String?

    public init(
        email: String? = nil, organization: String? = nil, subscriptionType: String? = nil,
        tokenSource: String? = nil, apiKeySource: String? = nil, apiProvider: String? = nil
    ) {
        self.email = email
        self.organization = organization
        self.subscriptionType = subscriptionType
        self.tokenSource = tokenSource
        self.apiKeySource = apiKeySource
        self.apiProvider = apiProvider
    }

    public init(json: Any?) throws {
        guard let object = json as? [String: Any] else { throw ClaudeUsageError.protocolFailure }
        func field(_ key: String) throws -> String? {
            guard let value = object[key], !(value is NSNull) else { return nil }
            guard let string = value as? String else { throw ClaudeUsageError.protocolFailure }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        self.init(
            email: try field("email"), organization: try field("organization"),
            subscriptionType: try field("subscriptionType"), tokenSource: try field("tokenSource"),
            apiKeySource: try field("apiKeySource"), apiProvider: try field("apiProvider")
        )
    }

    static let knownThirdPartyProviders: Set<String> = [
        "bedrock", "vertex", "foundry", "anthropicAws", "anthropicGoogleCloud", "mantle", "gateway"
    ]

    /// An API key with no claude.ai subscription: plan limits never apply.
    var isAPIKeyAccount: Bool {
        guard subscriptionType == nil, let apiKeySource else { return false }
        return apiKeySource != "none"
    }
}

/// A top-level window as reported: key missing, explicit null (or null utilization), or a value.
public enum ClaudeReportedWindow: Equatable, Sendable {
    case absent
    case notReported
    case value(UsageWindow)

    var window: UsageWindow? {
        if case .value(let window) = self { return window }
        return nil
    }
}

/// One successful `get_usage` answer, before merging with earlier readings.
public struct ClaudeUsageReading: Equatable, Sendable {
    public var fiveHour: ClaudeReportedWindow
    public var weekly: ClaudeReportedWindow
    /// Present `model_scoped` array (nil utilization entries already removed); nil when the key is absent.
    public var modelScoped: [ClaudeModelWindow]?
    /// Legacy per-model weekly windows, used only when `modelScoped` is nil.
    public var legacyModels: [String: (displayName: String, report: ClaudeReportedWindow)]
    public var account: ClaudeAccountInfo
    public var subscriptionType: String?
    public var receivedAt: Date
    public var claudeVersion: String?

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fiveHour == rhs.fiveHour && lhs.weekly == rhs.weekly && lhs.modelScoped == rhs.modelScoped
            && lhs.legacyModels.mapValues(\.report) == rhs.legacyModels.mapValues(\.report)
            && lhs.account == rhs.account && lhs.subscriptionType == rhs.subscriptionType
            && lhs.receivedAt == rhs.receivedAt && lhs.claudeVersion == rhs.claudeVersion
    }
}

/// The merged, displayable Claude reading.
public struct ClaudeUsageSnapshot: Equatable, Sendable {
    public var fiveHour: UsageWindow?
    public var weekly: UsageWindow?
    public var models: [ClaudeModelWindow]
    public var email: String?
    public var organization: String?
    public var subscriptionType: String?
    public var receivedAt: Date
    public var claudeVersion: String?

    public var source: String { "Claude Code \(claudeVersion ?? "unknown version") usage (experimental)" }
    public var reportsNoLimits: Bool { fiveHour == nil && weekly == nil && models.isEmpty }
}

/// The two Claude Code logins Vigil can read: the default `~/.claude` and an optional second
/// config folder (B49). Mirrors `CodexAccountID`.
public enum ClaudeAccountID: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case claude
    case claude2

    public var id: String { rawValue }
}

public enum ClaudeUsageError: Error, Equatable, Sendable {
    case executableUnavailable
    case executableUnsupported
    case claudeTooOld
    case isolationUnavailable
    case methodUnavailable
    case busy
    case loginRequired
    case unsupportedAccount
    case limitsUnavailable
    case timedOut
    case cancelled
    case childExited
    case protocolFailure
    case invalidLimits
    case cleanupFailed
    /// Model output or another sign of a live session; automatic refresh stops until manual retry.
    case unexpectedActivity
    /// A configured second-account folder that is not an existing directory; checked before spawn
    /// so the CLI never creates it.
    case configFolderMissing

    public var displayMessage: String {
        switch self {
        case .executableUnavailable, .executableUnsupported: "Claude Code native binary not found"
        case .claudeTooOld: "Claude Code too old for usage (needs 2.1.191+)"
        case .isolationUnavailable: "Isolation unavailable (managed policy present)"
        case .methodUnavailable: "Claude usage method unavailable"
        case .busy: "Another Vigil probe is already running"
        case .loginRequired: "Login required"
        case .unsupportedAccount: "Unsupported Claude account"
        case .limitsUnavailable: "Plan limits not reported"
        case .timedOut: "Probe timed out"
        case .cancelled: "Refresh cancelled"
        case .childExited: "Claude Code exited before replying"
        case .protocolFailure: "Unexpected Claude Code response"
        case .invalidLimits: "Invalid quota data"
        case .cleanupFailed: "Probe cleanup could not be confirmed"
        case .unexpectedActivity: "Probe stopped: unexpected model activity"
        case .configFolderMissing: "Folder not found"
        }
    }
}

public struct ClaudeUsageRow: Equatable, Sendable {
    public var snapshot: ClaudeUsageSnapshot?
    public var lastSuccess: Date?
    public var failure: ClaudeUsageError?
    public var isRefreshing = false
    public var previousAccount = false
    public var hasPartialStaleWindow = false
    /// The snapshot came from `last-usage.json` at launch, not from a probe this session.
    public var isCached = false
    var pendingIdentity: String?

    public init() {}

    /// Both rows read the same claude.ai login (B49 same-login guard). Compared in memory only;
    /// the identity is never shown or stored.
    public static func isSameLogin(_ first: ClaudeUsageRow, _ second: ClaudeUsageRow) -> Bool {
        guard let a = first.snapshot, let b = second.snapshot,
              let left = identity(email: a.email, organization: a.organization),
              let right = identity(email: b.email, organization: b.organization) else { return false }
        return left == right
    }

    /// A fresh reading replaces cached values outright: no merge, no identity comparison.
    public mutating func apply(_ reading: ClaudeUsageReading) {
        if isCached {
            snapshot = nil
            isCached = false
            hasPartialStaleWindow = false
        }
        var replacesConfirmedIdentity = false
        let newIdentity = Self.identity(email: reading.account.email, organization: reading.account.organization)
        if let old = snapshot {
            let oldIdentity = Self.identity(email: old.email, organization: old.organization)
            if oldIdentity != newIdentity, oldIdentity != nil || newIdentity != nil {
                // Missing identity on either side never silently merges data across accounts.
                if pendingIdentity != (newIdentity ?? "") {
                    pendingIdentity = newIdentity ?? ""
                    previousAccount = true
                    failure = nil
                    isRefreshing = false
                    return
                }
                replacesConfirmedIdentity = true
            }
        }

        let retained = replacesConfirmedIdentity ? nil : snapshot
        var partialStale = false
        func merge(_ report: ClaudeReportedWindow, _ old: UsageWindow?) -> UsageWindow? {
            switch report {
            case .value(let window): return window
            case .notReported: return nil
            case .absent:
                if old != nil { partialStale = true }
                return old
            }
        }

        var models: [ClaudeModelWindow]
        if let scoped = reading.modelScoped {
            models = scoped
        } else {
            models = retained?.models ?? []
            for (id, legacy) in reading.legacyModels.sorted(by: { $0.key < $1.key }) {
                switch legacy.report {
                case .value(let window):
                    let entry = ClaudeModelWindow(id: id, displayName: legacy.displayName, window: window)
                    if let index = models.firstIndex(where: { $0.id == id }) { models[index] = entry } else { models.append(entry) }
                case .notReported:
                    models.removeAll { $0.id == id }
                case .absent:
                    break
                }
            }
            if models.contains(where: { $0.window.observedAt < reading.receivedAt }) { partialStale = true }
        }

        snapshot = ClaudeUsageSnapshot(
            fiveHour: merge(reading.fiveHour, retained?.fiveHour),
            weekly: merge(reading.weekly, retained?.weekly),
            models: models,
            email: reading.account.email,
            organization: reading.account.organization,
            subscriptionType: reading.subscriptionType ?? reading.account.subscriptionType,
            receivedAt: reading.receivedAt,
            claudeVersion: reading.claudeVersion
        )
        hasPartialStaleWindow = partialStale
        lastSuccess = reading.receivedAt
        failure = nil
        isRefreshing = false
        previousAccount = false
        pendingIdentity = nil
    }

    public mutating func apply(error: ClaudeUsageError) {
        failure = error
        isRefreshing = false
        if error == .unsupportedAccount {
            snapshot = nil
            lastSuccess = nil
            previousAccount = false
            hasPartialStaleWindow = false
            isCached = false
            pendingIdentity = nil
        }
    }

    /// Stale after `2 × cadence + 25` s (625 s at the default 5 min cadence).
    public func isStale(elapsedSinceSuccess: TimeInterval, cadence: TimeInterval = 300) -> Bool {
        hasPartialStaleWindow || isAccountStale(elapsedSinceSuccess: elapsedSinceSuccess, cadence: cadence)
    }

    /// Stale for the whole reading, ignoring a retained window (which carries its own age).
    public func isAccountStale(elapsedSinceSuccess: TimeInterval, cadence: TimeInterval = 300) -> Bool {
        failure != nil || previousAccount || elapsedSinceSuccess > 2 * cadence + 25
    }

    static func identity(email: String?, organization: String?) -> String? {
        guard let email = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !email.isEmpty else { return nil }
        if let organization = organization?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !organization.isEmpty {
            return "\(email)|\(organization)"
        }
        return email
    }
}

public enum ClaudeUsageParser {
    /// Parses the payload of a successful `get_usage` control response for an account that
    /// `classify(account:)` accepted.
    public static func reading(
        from usage: Any,
        account: ClaudeAccountInfo,
        receivedAt: Date = Date(),
        claudeVersion: String? = nil
    ) throws -> ClaudeUsageReading {
        guard let root = usage as? [String: Any] else { throw ClaudeUsageError.protocolFailure }
        guard let available = root["rate_limits_available"] as? NSNumber, CFGetTypeID(available) == CFBooleanGetTypeID() else {
            throw ClaudeUsageError.protocolFailure
        }
        var subscription: String?
        if let value = root["subscription_type"], !(value is NSNull) {
            guard let string = value as? String else { throw ClaudeUsageError.protocolFailure }
            subscription = string
        }
        try requireIsolatablePlan(subscription)
        guard available.boolValue else {
            if subscription == nil && account.isAPIKeyAccount { throw ClaudeUsageError.unsupportedAccount }
            // Logged out (measured 2026-09-22): no subscription and no plan limits.
            if subscription == nil && (account.tokenSource == nil || account.tokenSource == "none") {
                throw ClaudeUsageError.loginRequired
            }
            throw ClaudeUsageError.limitsUnavailable
        }
        guard let limitsValue = root["rate_limits"], !(limitsValue is NSNull) else {
            throw ClaudeUsageError.limitsUnavailable
        }
        guard let limits = limitsValue as? [String: Any] else { throw ClaudeUsageError.invalidLimits }

        let fiveHour = try window(limits, "five_hour", duration: 300, receivedAt: receivedAt)
        let weekly = try window(limits, "seven_day", duration: 10_080, receivedAt: receivedAt)

        var modelScoped: [ClaudeModelWindow]?
        if limits.keys.contains("model_scoped") {
            guard let entries = limits["model_scoped"] as? [Any] else { throw ClaudeUsageError.invalidLimits }
            var seen = Set<String>()
            var windows: [ClaudeModelWindow] = []
            for entry in entries {
                guard let object = entry as? [String: Any], let name = object["display_name"] as? String else {
                    throw ClaudeUsageError.invalidLimits
                }
                let id = normalizedID(name)
                guard !id.isEmpty, seen.insert(id).inserted else { throw ClaudeUsageError.invalidLimits }
                if let window = try windowValue(object, duration: 10_080, receivedAt: receivedAt) {
                    windows.append(ClaudeModelWindow(id: id, displayName: name.trimmingCharacters(in: .whitespacesAndNewlines), window: window))
                }
            }
            modelScoped = windows
        }

        var legacy: [String: (displayName: String, report: ClaudeReportedWindow)] = [:]
        if modelScoped == nil {
            for (key, name) in [("seven_day_opus", "Opus"), ("seven_day_sonnet", "Sonnet")] {
                let report = try window(limits, key, duration: 10_080, receivedAt: receivedAt)
                if report != .absent { legacy[normalizedID(name)] = (name, report) }
            }
        }

        return ClaudeUsageReading(
            fiveHour: fiveHour,
            weekly: weekly,
            modelScoped: modelScoped,
            legacyModels: modelScoped == nil ? legacy : [:],
            account: account,
            subscriptionType: subscription,
            receivedAt: receivedAt,
            claudeVersion: claudeVersion
        )
    }

    /// Rejects accounts before `get_usage`: explicit third-party providers and API-key sessions
    /// are unsupported, and unknown provider values are a protocol state. Claude Code 2.1.278
    /// reports only `apiProvider`/`tokenSource` here for both logged-in and logged-out sessions,
    /// so login state is decided from the `get_usage` answer instead.
    public static func classify(account: ClaudeAccountInfo) throws {
        if let provider = account.apiProvider, provider != "firstParty" {
            if ClaudeAccountInfo.knownThirdPartyProviders.contains(provider) { throw ClaudeUsageError.unsupportedAccount }
            throw ClaudeUsageError.protocolFailure
        }
        if account.isAPIKeyAccount { throw ClaudeUsageError.unsupportedAccount }
        try requireIsolatablePlan(account.subscriptionType)
    }

    /// Team and Enterprise organizations can deliver server-managed settings (hooks, policy
    /// helpers) that disableAllHooks cannot switch off, so isolation cannot be established.
    static func requireIsolatablePlan(_ plan: String?) throws {
        if let plan = plan?.lowercased(), plan == "team" || plan == "enterprise" {
            throw ClaudeUsageError.isolationUnavailable
        }
    }

    public static func normalizedID(_ displayName: String) -> String {
        displayName.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive], locale: nil).lowercased()
    }

    private static func window(_ limits: [String: Any], _ key: String, duration: Int, receivedAt: Date) throws -> ClaudeReportedWindow {
        guard let value = limits[key] else { return .absent }
        if value is NSNull { return .notReported }
        guard let object = value as? [String: Any] else { throw ClaudeUsageError.invalidLimits }
        return try windowValue(object, duration: duration, receivedAt: receivedAt).map(ClaudeReportedWindow.value) ?? .notReported
    }

    private static func windowValue(_ object: [String: Any], duration: Int, receivedAt: Date) throws -> UsageWindow? {
        guard let raw = object["utilization"], !(raw is NSNull) else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              UsageWindow.isValidUsedPercent(number.doubleValue) else { throw ClaudeUsageError.invalidLimits }
        var reset: Date?
        if let rawReset = object["resets_at"], !(rawReset is NSNull) {
            guard let string = rawReset as? String, let date = parseISO8601(string) else { throw ClaudeUsageError.invalidLimits }
            reset = date
        }
        return UsageWindow(durationMinutes: duration, usedPercent: number.doubleValue, resetsAt: reset, observedAt: receivedAt)
    }

    static func parseISO8601(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
}
