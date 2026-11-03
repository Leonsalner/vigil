import Foundation

/// The `SleepDisabled` value in `pmset -g` output.
enum SettingValue: String, Sendable, Equatable {
    /// Header present, key line absent: effectively 0 (pmconfigd activates only on true).
    case absent
    case zero
    case one

    var isOff: Bool { self != .one }
}

enum ReadOutcome: Equatable, Sendable {
    case value(SettingValue)
    case unknown
}

/// Readback parsing: only one complete, unambiguous `System-wide power settings:` block is accepted.
enum PmsetReadback {
    static let header = "System-wide power settings:"
    static let outputCap = 64 * 1024

    static func parse(stdout: Data, exitStatus: Int32, truncated: Bool) -> ReadOutcome {
        guard !truncated, exitStatus == 0, stdout.count <= outputCap,
              let text = String(data: stdout, encoding: .utf8) else { return .unknown }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let headerIndices = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces) == header }
        guard headerIndices.count == 1, let start = headerIndices.first else { return .unknown }
        var found: SettingValue?
        var index = start + 1
        // The block is the indented lines that follow the header.
        while index < lines.count, let first = lines[index].first, first == " " || first == "\t" {
            let fields = lines[index].split(whereSeparator: { $0 == " " || $0 == "\t" })
            if fields.first == "SleepDisabled" {
                guard found == nil, fields.count == 2 else { return .unknown }
                switch fields[1] {
                case "0": found = .zero
                case "1": found = .one
                default: return .unknown
                }
            }
            index += 1
        }
        // A SleepDisabled line outside the block is ambiguous.
        let outside = lines.indices.filter { ($0 <= start || $0 >= index) && lines[$0].contains("SleepDisabled") }
        guard outside.isEmpty else { return .unknown }
        return .value(found ?? .absent)
    }
}
