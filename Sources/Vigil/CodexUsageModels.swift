import Foundation

public enum CodexAccountID: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case codex
    case codex2

    public var id: String { rawValue }
    public var displayName: String { rawValue }

    /// The first account's fixed `~/.codex`; nil for the second, whose folder the user chooses.
    public func homeURL(userHome: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        self == .codex ? userHome.appendingPathComponent(".codex", isDirectory: true) : nil
    }
}

/// The second Codex account's home, shared by its store and the probe. nil means none chosen,
/// which reads as missing.
public final class CodexHomeFolder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URL?

    public init(_ url: URL? = nil) { stored = url }

    public var url: URL? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

public struct UsageWindow: Equatable, Sendable {
    public let durationMinutes: Int
    public let usedPercent: Double
    public let resetsAt: Date?
    public let observedAt: Date

    public var barFraction: Double { min(1, max(0, usedPercent / 100)) }

    /// A usable reported percent: finite, not negative, and not absurd (over 1000%).
    static func isValidUsedPercent(_ value: Double) -> Bool { value.isFinite && value >= 0 && value <= 1000 }

    /// Nothing used, and either no reset time or one that slides with each reading. At 0% the
    /// provider reports `resetsAt = observedAt + the full window`, so it never counts down.
    public var isNotStarted: Bool {
        guard let resetsAt else { return usedPercent <= 0 }
        return usedPercent <= 0
            && abs(resetsAt.timeIntervalSince(observedAt.addingTimeInterval(Double(durationMinutes) * 60))) <= 120
    }

    /// This window's own observation age; a retained window can be older than its snapshot.
    public func age(at now: Date) -> TimeInterval { max(0, now.timeIntervalSince(observedAt)) }
}

public struct BankedReset: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let expiry: Date?
    /// The provider's opaque credit id, kept in memory only for a confirmed use; never shown or stored.
    let id: String?

    public init(expiry: Date? = nil, id: String? = nil) {
        self.expiry = expiry
        self.id = id
    }

    public var description: String { "BankedReset(expiry: \(expiry.map { "\($0)" } ?? "nil"))" }
    public var debugDescription: String { description }
}

public struct BankedResets: Equatable, Sendable {
    public let count: Int
    public let soonestExpiry: Date?
    public let available: [BankedReset]

    public var missingDetailCount: Int { max(0, count - available.count) }

    /// The soonest reported available reset (ties keep source order, unknown expiry last);
    /// nil when only a count is reported.
    public var nextToUse: BankedReset? { count > 0 ? available.first : nil }

    public init(count: Int, soonestExpiry: Date? = nil, available: [BankedReset] = []) {
        self.count = count
        self.available = available.sorted {
            switch ($0.expiry, $1.expiry) {
            case (.some(let lhs), .some(let rhs)): lhs < rhs
            case (.some, .none): true
            default: false
            }
        }
        self.soonestExpiry = soonestExpiry ?? available.compactMap(\.expiry).min()
    }
}

public struct CodexUsageSnapshot: Equatable, Sendable {
    public let limitID: String?
    public let fiveHour: UsageWindow?
    public let weekly: UsageWindow?
    public let email: String?
    public let accountID: String?
    public let source: String
    public let receivedAt: Date
    public let codexVersion: String?
    public let bankedResets: BankedResets?

    public init(
        limitID: String?, fiveHour: UsageWindow?, weekly: UsageWindow?,
        email: String? = nil, accountID: String? = nil,
        source: String = "Codex app-server", receivedAt: Date,
        codexVersion: String? = nil, bankedResets: BankedResets? = nil
    ) {
        self.limitID = limitID
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.email = email
        self.accountID = accountID
        self.source = source
        self.receivedAt = receivedAt
        self.codexVersion = codexVersion
        self.bankedResets = bankedResets
    }
}

public enum CodexUsageError: Error, Equatable, Sendable {
    case executableUnavailable
    case busy
    case loginRequired
    case unsupportedAccount
    case timedOut
    case cancelled
    case childExited
    case protocolFailure
    case wrongHome
    case noGeneralBucket
    case invalidLimits
    case cleanupFailed
    /// The fixed `CODEX_HOME` is not an existing directory; no child was launched.
    case accountHomeMissing

    public var displayMessage: String {
        switch self {
        case .accountHomeMissing: "Account folder not found"
        case .executableUnavailable: "Codex executable unavailable"
        case .busy: "Another Vigil probe is already running"
        case .loginRequired: "Login required"
        case .unsupportedAccount: "Unsupported Codex account"
        case .timedOut: "Probe timed out"
        case .cancelled: "Refresh cancelled"
        case .childExited: "Codex exited before replying"
        case .protocolFailure: "Unexpected Codex response"
        case .wrongHome: "Codex returned a different account home"
        case .noGeneralBucket: "No general Codex bucket"
        case .invalidLimits: "Invalid quota data"
        case .cleanupFailed: "Probe cleanup could not be confirmed"
        }
    }
}

public struct CodexUsageRow: Identifiable, Equatable, Sendable {
    public let account: CodexAccountID
    public var snapshot: CodexUsageSnapshot?
    public var lastSuccess: Date?
    public var failure: CodexUsageError?
    public var isRefreshing = false
    public var previousAccount = false
    public var hasPartialStaleWindow = false
    /// The snapshot came from `last-usage.json` at launch, not from a probe this session.
    public var isCached = false
    var pendingIdentity: String?

    public var id: CodexAccountID { account }

    public init(account: CodexAccountID) { self.account = account }

    /// A fresh reading replaces cached values outright: no merge, no identity comparison.
    public mutating func apply(_ newSnapshot: CodexUsageSnapshot) {
        if isCached {
            snapshot = nil
            isCached = false
            hasPartialStaleWindow = false
        }
        var replacesConfirmedIdentity = false
        if let old = snapshot {
            let oldIdentity = Self.identity(of: old)
            let newIdentity = Self.identity(of: newSnapshot)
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

        let retainedSnapshot = replacesConfirmedIdentity ? nil : snapshot
        let merged = CodexUsageSnapshot(
            limitID: newSnapshot.limitID,
            fiveHour: newSnapshot.fiveHour ?? retainedSnapshot?.fiveHour,
            weekly: newSnapshot.weekly ?? retainedSnapshot?.weekly,
            email: newSnapshot.email,
            accountID: newSnapshot.accountID,
            source: newSnapshot.source,
            receivedAt: newSnapshot.receivedAt,
            codexVersion: newSnapshot.codexVersion,
            bankedResets: newSnapshot.bankedResets
        )
        // Only a window retained from an earlier reading is stale; a window the account does
        // not report at all (e.g. codex2 without a 5 h limit) is simply absent.
        hasPartialStaleWindow = (newSnapshot.fiveHour == nil && merged.fiveHour != nil)
            || (newSnapshot.weekly == nil && merged.weekly != nil)
        snapshot = merged
        lastSuccess = newSnapshot.receivedAt
        failure = nil
        isRefreshing = false
        previousAccount = false
        pendingIdentity = nil
    }

    public mutating func apply(error: CodexUsageError) {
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

    /// Stale at `2 × cadence + 20` s (620 s at the default 5 min cadence).
    public func isStale(elapsedSinceSuccess: TimeInterval, cadence: TimeInterval = 300) -> Bool {
        hasPartialStaleWindow || isAccountStale(elapsedSinceSuccess: elapsedSinceSuccess, cadence: cadence)
    }

    /// Stale for the whole reading, ignoring a retained window (which carries its own age).
    public func isAccountStale(elapsedSinceSuccess: TimeInterval, cadence: TimeInterval = 300) -> Bool {
        failure != nil || previousAccount || elapsedSinceSuccess >= 2 * cadence + 20
    }

    static func identity(of snapshot: CodexUsageSnapshot) -> String? {
        if let accountID = snapshot.accountID?.trimmingCharacters(in: .whitespacesAndNewlines), !accountID.isEmpty {
            return "id:\(accountID.lowercased())"
        }
        if let email = snapshot.email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            return "email:\(email.lowercased())"
        }
        return nil
    }
}

public enum CodexUsageParser {
    public static func snapshot(
        from data: Data,
        receivedAt: Date = Date(),
        email: String? = nil,
        accountID: String? = nil,
        codexVersion: String? = nil
    ) throws -> CodexUsageSnapshot {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CodexUsageError.protocolFailure
        }

        let selected: [String: Any]
        if let map = root["rateLimitsByLimitId"] as? [String: Any], map.keys.contains("codex") {
            if map["codex"] is NSNull {
                selected = try legacy(from: root)
            } else if let codex = map["codex"] as? [String: Any] {
                selected = codex
            } else {
                throw CodexUsageError.invalidLimits
            }
        } else {
            selected = try legacy(from: root)
        }

        let limitID = selected["limitId"] as? String
        if let limitID, limitID != "codex" { throw CodexUsageError.noGeneralBucket }
        var windows: [Int: UsageWindow] = [:]
        for key in ["primary", "secondary"] {
            guard let value = selected[key], !(value is NSNull) else { continue }
            guard let object = value as? [String: Any] else { throw CodexUsageError.invalidLimits }
            // Whole minutes only: a fractional or huge value is invalid, never truncated or trapped.
            guard let minutes = numeric(object["windowDurationMins"]), minutes.isFinite,
                  minutes.rounded() == minutes, abs(minutes) <= 1_000_000_000,
                  let used = numeric(object["usedPercent"]), UsageWindow.isValidUsedPercent(used) else {
                throw CodexUsageError.invalidLimits
            }
            let duration = Int(minutes)
            guard duration == 300 || duration == 10_080 else { continue }
            guard windows[duration] == nil else { throw CodexUsageError.invalidLimits }
            var reset: Date?
            if let raw = object["resetsAt"], !(raw is NSNull) {
                guard let seconds = numeric(raw), seconds.isFinite, seconds > 0,
                      seconds <= 253_402_300_799 else { throw CodexUsageError.invalidLimits }
                reset = Date(timeIntervalSince1970: seconds)
            }
            windows[duration] = UsageWindow(
                durationMinutes: duration,
                usedPercent: used,
                resetsAt: reset,
                observedAt: receivedAt
            )
        }
        guard !windows.isEmpty else { throw CodexUsageError.invalidLimits }
        return CodexUsageSnapshot(
            limitID: limitID,
            fiveHour: windows[300],
            weekly: windows[10_080],
            email: email,
            accountID: accountID,
            receivedAt: receivedAt,
            codexVersion: codexVersion,
            bankedResets: bankedResets(root["rateLimitResetCredits"])
        )
    }

    private static func bankedResets(_ value: Any?) -> BankedResets? {
        guard let object = value as? [String: Any], let count = numeric(object["availableCount"]),
              count.isFinite, count >= 0, count.rounded() == count, count < Double(Int.max) else { return nil }
        let available = (object["credits"] as? [Any] ?? []).compactMap { raw -> BankedReset? in
            guard let credit = raw as? [String: Any], credit["status"] as? String == "available" else { return nil }
            var expiry: Date?
            if let seconds = numeric(credit["expiresAt"]), seconds.isFinite, seconds > 0, seconds <= 253_402_300_799 {
                expiry = Date(timeIntervalSince1970: seconds)
            }
            let id = (credit["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return BankedReset(expiry: expiry, id: id?.isEmpty == false ? id : nil)
        }
        return BankedResets(count: Int(count), available: available)
    }

    private static func legacy(from root: [String: Any]) throws -> [String: Any] {
        guard let top = root["rateLimits"] as? [String: Any] else {
            throw CodexUsageError.invalidLimits
        }
        if let id = top["limitId"] as? String, id != "codex" {
            throw CodexUsageError.noGeneralBucket
        }
        return top
    }

    private static func numeric(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }
}

/// One confirmed banked-reset use: the account it was confirmed for and, when reported, the credit.
public struct CodexResetRequest: Equatable, Sendable {
    public let account: CodexAccountID
    /// `CodexUsageRow.identity` at confirmation; the preflight read must match it.
    public let expectedIdentity: String
    /// Omitted from the request when nil, so the provider chooses the credit.
    let creditID: String?
    public let expiry: Date?

    init(account: CodexAccountID, expectedIdentity: String, creditID: String?, expiry: Date?) {
        self.account = account
        self.expectedIdentity = expectedIdentity
        self.creditID = creditID
        self.expiry = expiry
    }

    public var providerChooses: Bool { creditID == nil }
}

public enum CodexResetOutcome: Equatable, Sendable {
    case reset, alreadyRedeemed, nothingToReset, noCredit
    /// Stopped before the consume request was written.
    case notSent(CodexUsageError)
    /// The preflight read no longer matched the confirmed account or credit; nothing was sent.
    case targetChanged
    /// JSON-RPC -32601 for the consume method.
    case unsupported
    /// The consume request may have been delivered but no usable reply arrived.
    case unknown
}

public struct CodexResetReport: Equatable, Sendable {
    public var outcome: CodexResetOutcome
    /// The post-use read, or the preflight read when the operation stopped before consume.
    public var reading: CodexUsageSnapshot?
    /// The post-reply read failed; values stay last known.
    public var refreshFailure: CodexUsageError?

    public init(outcome: CodexResetOutcome, reading: CodexUsageSnapshot? = nil, refreshFailure: CodexUsageError? = nil) {
        self.outcome = outcome
        self.reading = reading
        self.refreshFailure = refreshFailure
    }

    /// Fixed user-facing text; never server messages or credit ids.
    public var statusText: String {
        let noRefresh = refreshFailure != nil ? " · couldn’t refresh limits" : ""
        switch outcome {
        case .reset: return refreshFailure == nil && reading != nil ? "Reset used" : "Reset applied; couldn’t refresh limits"
        case .alreadyRedeemed: return "This reset attempt was already applied" + noRefresh
        case .nothingToReset: return "No current limit window could be reset" + noRefresh
        case .noCredit: return "No reset available" + noRefresh
        case .notSent(let error): return "Reset wasn’t sent · \(error.displayMessage)"
        case .targetChanged: return "Reset wasn’t sent · reset details changed; review and try again"
        case .unsupported: return "Not supported by this Codex" + noRefresh
        case .unknown: return "Reset result unknown; refresh to check"
        }
    }

    public var isUnknown: Bool { outcome == .unknown }
    public var isSuccess: Bool { outcome == .reset && refreshFailure == nil && reading != nil }
    public var isError: Bool {
        switch outcome {
        case .notSent, .unsupported, .unknown: true
        case .reset: !isSuccess
        default: false
        }
    }
}

public enum CodexResetStatus: Equatable, Sendable {
    case running
    case finished(CodexResetReport)

    public var report: CodexResetReport? {
        if case .finished(let report) = self { return report }
        return nil
    }
}

/// Whether "Use Reset…" is offered: hidden without a usable count, disabled with a reason.
public enum CodexResetAvailability: Equatable, Sendable {
    case hidden
    case disabled(String)
    case available(CodexResetRequest)
}
