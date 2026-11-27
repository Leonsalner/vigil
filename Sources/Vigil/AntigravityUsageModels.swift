import VigilCLICore
import Foundation
import CoreFoundation

public struct AntigravityBucket: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let group: String
    public let description: String
    public let rawWindow: String
    public let usedPercent: Double?
    public let resetsAt: Date?
    public let observedAt: Date

    public static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
    public var durationMinutes: Int? {
        switch rawWindow { case "5h": 300; case "weekly": 10_080; default: nil }
    }
    public var limitGroup: AntigravityLimitGroup {
        AntigravityBucketPresentation.group(id: id, name: name, groupName: group, description: description)
    }
    public var isShared: Bool { limitGroup == .shared }
    public var window: UsageWindow? {
        guard let durationMinutes, let usedPercent, UsageWindow.isValidUsedPercent(usedPercent) else { return nil }
        return UsageWindow(durationMinutes: durationMinutes, usedPercent: usedPercent, resetsAt: resetsAt, observedAt: observedAt)
    }
    public var unavailableReason: String? { durationMinutes == nil ? "Window unknown" : usedPercent == nil ? "Invalid quota data" : nil }
    public var label: String {
        AntigravityBucketPresentation.displayName(id: id, name: name, groupName: group, description: description, rawWindow: rawWindow)
    }

    var key: QuotaKey { QuotaKey(provider: "antigravity", slot: "antigravity", durationMinutes: durationMinutes ?? 0, modelID: id) }
    var kind: MenuBarWindowKind { .bucket(id) }
    static func ordered(_ buckets: [Self]) -> [Self] {
        let known = ["gemini-5h", "gemini-weekly", "gemini-argon-wtu-weekly", "3p-5h", "3p-weekly"]
        return buckets.sorted {
            let a = known.firstIndex(of: $0.id) ?? known.count, b = known.firstIndex(of: $1.id) ?? known.count
            return a == b ? $0.id < $1.id : a < b
        }
    }
}

public struct AntigravityUsageReading: Equatable, Sendable {
    public var buckets: [AntigravityBucket]
    public var receivedAt: Date
}

public enum AntigravityUsageError: Error, Equatable, Sendable {
    case executableUnavailable, busy, timedOut, cancelled, childExited, protocolFailure, unexpectedActivity, cleanupFailed
    public var displayMessage: String {
        switch self {
        case .executableUnavailable: "Antigravity CLI (agy) not found"
        case .busy: "Another Vigil probe is already running"
        case .timedOut: "Probe timed out"
        case .cancelled: "Refresh cancelled"
        case .childExited: "Antigravity CLI exited unsuccessfully"
        case .protocolFailure: "Unexpected Antigravity response"
        case .unexpectedActivity: "Probe stopped: unexpected model activity"
        case .cleanupFailed: "Probe cleanup could not be confirmed"
        }
    }
}

public struct AntigravityUsageRow: Equatable, Sendable {
    public var snapshot: AntigravityUsageReading?
    public var failure: AntigravityUsageError?
    public var isRefreshing = false
    public var isCached = false
    public init() {}
    public mutating func apply(_ reading: AntigravityUsageReading) {
        let reported = Set(reading.buckets.map(\.id))
        var buckets = (isCached ? [] : snapshot?.buckets ?? []).filter { $0.limitGroup != .argon || reported.contains($0.id) }
        for bucket in reading.buckets {
            if let index = buckets.firstIndex(where: { $0.id == bucket.id }) {
                if bucket.window != nil || buckets[index].window == nil { buckets[index] = bucket }
            } else { buckets.append(bucket) }
        }
        snapshot = .init(buckets: AntigravityBucket.ordered(buckets), receivedAt: reading.receivedAt)
        isCached = false
        failure = nil
        isRefreshing = false
    }
}

public enum AntigravityUsageParser {
    public static func reading(from data: Data, receivedAt: Date = Date()) throws -> AntigravityUsageReading {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AntigravityUsageError.protocolFailure }
        let rawTurns = root["num_turns"] as? NSNumber
        let rawConversation = root["conversation_id"] as? String
        if let turns = rawTurns, CFGetTypeID(turns) != CFBooleanGetTypeID(), turns.doubleValue > 0 {
            throw AntigravityUsageError.unexpectedActivity
        }
        if let conversation = rawConversation, !conversation.isEmpty { throw AntigravityUsageError.unexpectedActivity }
        guard let turns = rawTurns, CFGetTypeID(turns) != CFBooleanGetTypeID(),
              turns.doubleValue.isFinite, turns.doubleValue.rounded() == turns.doubleValue,
              rawConversation != nil else { throw AntigravityUsageError.protocolFailure }
        guard turns.doubleValue == 0, root["status"] as? String == "SUCCESS",
              let command = root["command"] as? [String: Any], command["name"] as? String == "usage",
              let body = command["data"] as? [String: Any], let groups = body["groups"] as? [[String: Any]] else {
            throw AntigravityUsageError.protocolFailure
        }
        var seen = Set<String>(), buckets: [AntigravityBucket] = []
        func clean(_ value: Any?) -> String { MenuBarText.sanitize(String((value as? String ?? "").prefix(160))) }
        for group in groups {
            guard group["name"] is String, let entries = group["buckets"] as? [[String: Any]] else { throw AntigravityUsageError.protocolFailure }
            for entry in entries {
                guard let id = entry["id"] as? String, AntigravityBucket.validID(id), seen.insert(id).inserted else {
                    throw AntigravityUsageError.protocolFailure
                }
                let number = entry["remaining_fraction"] as? NSNumber
                let fraction = number.flatMap { CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite && (0...1).contains($0.doubleValue) ? $0.doubleValue : nil }
                buckets.append(.init(id: id, name: clean(entry["name"]), group: clean(group["name"]),
                                     description: clean(entry["description"]), rawWindow: clean(entry["window"]),
                                     usedPercent: fraction.map { 100 * (1 - $0) },
                                     resetsAt: (entry["reset_time"] as? String).flatMap(ClaudeUsageParser.parseISO8601), observedAt: receivedAt))
            }
        }
        return .init(buckets: AntigravityBucket.ordered(buckets), receivedAt: receivedAt)
    }
}

struct AntigravityGroupSwitch: Equatable {
    let group: AntigravityLimitGroup
    let status: String?
    static func options(buckets: [AntigravityBucket], visibility: AntigravityVisibility, hasReadSinceLaunch: Bool) -> [Self] {
        let reported = Set(buckets.map(\.limitGroup))
        return AntigravityLimitGroup.allCases.filter { ($0 != .other && $0 != .argon) || reported.contains($0) }.map { group in
            Self(group: group, status: reported.contains(group) ? nil : !hasReadSinceLaunch && !visibility.includes(group) ? "Hidden; not read since launch" : "Not reported")
        }
    }
}
