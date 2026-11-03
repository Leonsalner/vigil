import Foundation

/// Whether a usage source is set up on this Mac, which decides if its panel section is shown.
/// "Not set up" is distinct from a failure: a configured account that fails stays visible.
public enum UsageAvailability: Equatable, Sendable {
    /// Setup metadata could not be determined yet; shown so a failing account is never hidden.
    case checking
    case present
    case notSetUp

    public var isVisible: Bool { self != .notSetUp }

    /// A Codex account. Any earlier evidence or substantive probe answer means present; only an
    /// account with no evidence and a definitely absent fixed home is not set up.
    public static func codex(_ row: CodexUsageRow, homeExists: Bool?) -> Self {
        if row.snapshot != nil || row.lastSuccess != nil || row.previousAccount { return .present }
        if let failure = row.failure, isSubstantive(failure) { return .present }
        switch homeExists {
        case true?: return .present
        case false?: return .notSetUp
        case nil: return .checking
        }
    }

    /// Claude. Not set up only when both the config directory and a native executable are
    /// definitely absent and there is no earlier evidence.
    public static func claude(
        _ row: ClaudeUsageRow, isPaused: Bool, configExists: Bool?, executableExists: Bool?
    ) -> Self {
        if row.snapshot != nil || row.lastSuccess != nil || row.previousAccount || isPaused { return .present }
        if let failure = row.failure, isSubstantive(failure) { return .present }
        if configExists == true || executableExists == true { return .present }
        if configExists == false && executableExists == false { return .notSetUp }
        return .checking
    }

    /// The optional second Claude account: hidden while its setting is off, and while its folder
    /// is definitely missing with no earlier evidence.
    public static func claude2(
        _ row: ClaudeUsageRow, isPaused: Bool, enabled: Bool, folderExists: Bool?
    ) -> Self {
        guard enabled else { return .notSetUp }
        if row.snapshot != nil || row.lastSuccess != nil || row.previousAccount || isPaused { return .present }
        if let failure = row.failure, isSubstantive(failure) { return .present }
        switch folderExists {
        case true?: return .present
        case false?: return .notSetUp
        case nil: return .checking
        }
    }

    /// Failures that say nothing about whether the account is configured.
    private static func isSubstantive(_ failure: CodexUsageError) -> Bool {
        switch failure {
        case .executableUnavailable, .accountHomeMissing, .busy, .cancelled: false
        default: true
        }
    }

    private static func isSubstantive(_ failure: ClaudeUsageError) -> Bool {
        switch failure {
        case .executableUnavailable, .executableUnsupported, .busy, .cancelled, .configFolderMissing: false
        default: true
        }
    }
}

/// Read-only setup metadata: existence and type checks only. Never opens credential files,
/// invokes a login, installs anything or creates a directory.
public enum UsageSetupCheck {
    /// True when `url` is an existing directory, following symlinks.
    public static func directoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.resolvingSymlinksInPath().path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    public static func codexHomeExists(_ account: CodexAccountID, userHome: URL) -> Bool {
        account.homeURL(userHome: userHome).map(directoryExists) ?? false
    }

    public static func claudeConfigExists(userHome: URL) -> Bool {
        directoryExists(userHome.appendingPathComponent(".claude", isDirectory: true))
    }

    /// A supported native executable, or one that is present but too old (still set up).
    public static func claudeExecutableExists(userHome: URL) -> Bool {
        do {
            _ = try ClaudeExecutableResolver.resolve(configuration: ClaudeProbeConfiguration(userHome: userHome))
            return true
        } catch ClaudeUsageError.claudeTooOld {
            return true
        } catch {
            return false
        }
    }
}
