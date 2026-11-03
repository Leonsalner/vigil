import Foundation

/// Which T3 provider instances use each Vigil account, so agents can launch a child on the
/// account that has quota left. Reads `~/.t3/userdata/settings.json` read-only and takes only
/// each `providerInstances.<id>`'s id, `driver` and `config.homePath`; no other field is read
/// or emitted. T3 may run an instance from a shadow home, so this matches the configured
/// homePath only.
public enum T3Instances {
    public static var defaultSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata/settings.json")
    }

    /// T3's built-in instances, which the file lists only when customised.
    static let builtIns = ["codex": "codex", "claudeAgent": "claudeAgent"]

    /// Each account's folder: the first accounts' fixed ones, and a second account's only once
    /// the user has chosen it.
    public static func defaultFolders(userHome: URL, codex2: URL? = nil, claude2: URL? = nil) -> [String: URL] {
        var folders = [
            "codex": userHome.appendingPathComponent(".codex"),
            "claude": userHome.appendingPathComponent(".claude"),
        ]
        folders["codex2"] = codex2
        folders["claude2"] = claude2
        return folders
    }

    /// account id → sorted instance ids (possibly empty); nil when the file is missing or unreadable.
    public static func map(settingsURL: URL = defaultSettingsURL, accountFolders: [String: URL], userHome: URL) -> [String: [String]]? {
        guard let data = try? Data(contentsOf: settingsURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        // id → (provider, home)
        var instances: [String: (provider: String, home: String?)] = [:]
        for (id, driver) in builtIns { instances[id] = (provider(driver)!, nil) }
        if let listed = root["providerInstances"] as? [String: Any] {
            for (id, value) in listed {
                guard let object = value as? [String: Any] else { continue }
                guard let driver = object["driver"] as? String, let provider = provider(driver) else {
                    instances[id] = nil
                    continue
                }
                let home = (object["config"] as? [String: Any])?["homePath"] as? String
                instances[id] = (provider, home?.isEmpty == false ? home : nil)
            }
        }
        var result: [String: [String]] = [:]
        for (account, folder) in accountFolders {
            let provider = CLIAccounts.provider(of: account)
            let target = paths(folder)
            result[account] = instances.compactMap { id, instance in
                guard instance.provider == provider else { return nil }
                let home = instance.home.map { expand($0, userHome: userHome) } ?? defaultHome(provider, userHome: userHome)
                return paths(home).isDisjoint(with: target) ? nil : id
            }.sorted()
        }
        return result
    }

    /// SU1 folder suggestions: each listed instance's configured homePath (expanded) for one
    /// provider ("codex" or "claude"), read-only from the same fields `map` reads; empty when
    /// the file is missing or unreadable.
    public static func homePaths(provider wanted: String, settingsURL: URL = defaultSettingsURL, userHome: URL) -> [URL] {
        guard let data = try? Data(contentsOf: settingsURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let listed = root["providerInstances"] as? [String: Any] else { return [] }
        return listed.keys.sorted().compactMap { id in
            guard let object = listed[id] as? [String: Any],
                  let driver = object["driver"] as? String, provider(driver) == wanted,
                  let home = (object["config"] as? [String: Any])?["homePath"] as? String, !home.isEmpty else { return nil }
            return expand(home, userHome: userHome)
        }
    }

    private static func provider(_ driver: String) -> String? {
        switch driver {
        case "codex": "codex"
        case "claudeAgent": "claude"
        default: nil
        }
    }

    private static func defaultHome(_ provider: String, userHome: URL) -> URL {
        userHome.appendingPathComponent(provider == "codex" ? ".codex" : ".claude")
    }

    static func expand(_ path: String, userHome: URL) -> URL {
        if path == "~" { return userHome }
        if path.hasPrefix("~/") { return userHome.appendingPathComponent(String(path.dropFirst(2))) }
        return URL(fileURLWithPath: path)
    }

    /// The standardised path and its symlink-resolved form, without a trailing slash.
    private static func paths(_ url: URL) -> Set<String> {
        func clean(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        return [clean(url.standardizedFileURL.path), clean(url.resolvingSymlinksInPath().path)]
    }
}
