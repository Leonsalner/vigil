import Foundation

public enum AntigravityLimitGroup: String, CaseIterable, Sendable {
    case gemini, argon, shared, other
    public var title: String {
        switch self { case .gemini: "Gemini"; case .argon: "Argon"; case .shared: "Claude & GPT"; case .other: "Other limits" }
    }
}

public struct AntigravityVisibility: Equatable, Sendable {
    public var gemini: Bool
    public var argon: Bool
    public var shared: Bool
    public var other: Bool
    public init(gemini: Bool = true, argon: Bool = true, shared: Bool = false, other: Bool = true) {
        self.gemini = gemini; self.argon = argon; self.shared = shared; self.other = other
    }
    public subscript(group: AntigravityLimitGroup) -> Bool {
        get { switch group { case .gemini: gemini; case .argon: argon; case .shared: shared; case .other: other } }
        set { switch group { case .gemini: gemini = newValue; case .argon: argon = newValue; case .shared: shared = newValue; case .other: other = newValue } }
    }
    public func includes(_ group: AntigravityLimitGroup) -> Bool { self[group] }
}

public enum AntigravityBucketPresentation {
    public static func sanitize(_ text: String, maxLength: Int = 40) -> String {
        let flattened = String(text.map { character in
            character.unicodeScalars.contains { CharacterSet.newlines.contains($0) || $0.properties.generalCategory == .control } ? " " : character
        })
        return String(flattened.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(maxLength)).trimmingCharacters(in: .whitespaces)
    }
    public static func displayName(id: String, name: String, groupName: String, description: String, rawWindow: String) -> String {
        let family = group(id: id, name: name, groupName: groupName, description: description)
        let fallback = [name, groupName, id].map { sanitize($0) }.first { !$0.isEmpty } ?? id
        let title = family == .other ? fallback : family.title
        let span = rawWindow == "5h" ? "5 hours" : rawWindow == "weekly" ? "weekly" : "Window unknown"
        return title + " · " + span
    }
    public static func group(id: String, name: String = "", groupName: String = "", description: String = "") -> AntigravityLimitGroup {
        let group = groupName.lowercased()
        if id.hasPrefix("3p-") || group.contains("claude") || group.contains("gpt") { return .shared }
        if id.hasPrefix("gemini-argon-") || name.lowercased().contains("argon") || description.lowercased().contains("argon") { return .argon }
        if id.hasPrefix("gemini-") || group.contains("gemini") { return .gemini }
        return .other
    }
}
