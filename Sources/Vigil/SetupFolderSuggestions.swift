import Foundation
import VigilCLICore

/// SU1: read-only second-account folder suggestions. Uses T3 instance homePaths for the
/// provider, then home-folder directory names starting with `.codex`/`.claude`. Only existence
/// and names are read; nothing inside those folders is opened.
enum SetupFolderSuggestions {
    static func suggestions(_ provider: AccountFolder.Provider, userHome: URL, t3SettingsURL: URL,
                            fileManager: FileManager = .default) -> [String] {
        let prefix = provider == .codex ? ".codex" : ".claude"
        let t3 = T3Instances.homePaths(provider: provider == .codex ? "codex" : "claude", settingsURL: t3SettingsURL, userHome: userHome)
        let names = ((try? fileManager.contentsOfDirectory(atPath: userHome.path)) ?? [])
            .filter { $0.lowercased().hasPrefix(prefix) }
            .sorted()
            .map { userHome.appendingPathComponent($0, isDirectory: true) }
        var result: [String] = []
        for url in t3 + names {
            // Validation drops the first account's folder, `.claude.json`, `.t3` and the other provider.
            guard let folder = try? AccountFolder.validate(url.path, provider: provider, userHome: userHome),
                  UsageSetupCheck.directoryExists(folder.url), !result.contains(folder.text) else { continue }
            result.append(folder.text)
        }
        return result
    }

    /// Whether the first account's folder (`~/.codex` or `~/.claude`) exists.
    static func primaryFound(_ provider: AccountFolder.Provider, userHome: URL) -> Bool {
        UsageSetupCheck.directoryExists(userHome.appendingPathComponent(provider == .codex ? ".codex" : ".claude", isDirectory: true))
    }

    /// Whether the Devin CLI cache folder exists; neither `~/.cache/devin` nor its `cli` folder
    /// may be a symlink, and no file in it is opened.
    static func devinFound(userHome: URL) -> Bool {
        let folder = DevinUsageReader.folder(userHome: userHome)
        return [folder.deletingLastPathComponent(), folder].allSatisfy {
            (try? FileManager.default.attributesOfItem(atPath: $0.path)[.type] as? FileAttributeType) == .typeDirectory
        }
    }
}
