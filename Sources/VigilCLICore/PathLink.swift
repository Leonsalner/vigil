import Foundation

/// "Add to PATH…": links `~/.local/bin/vigil` to the bundled helper. Runs only after the user
/// confirms. An existing symlink is replaced; anything else at that path is never touched.
public enum CLIPathLink {
    public enum Outcome: Equatable, Sendable {
        case created
        case alreadyLinked
        case replacedLink
        case refused(String)
    }

    public static func defaultLinkURL(userHome: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        userHome.appendingPathComponent(".local/bin/vigil")
    }

    public static func link(target: URL, at link: URL, fileManager: FileManager = .default) -> Outcome {
        let path = link.path
        var replacing = false
        if let type = try? fileManager.attributesOfItem(atPath: path)[.type] as? FileAttributeType {
            guard type == .typeSymbolicLink else { return .refused("\(path) already exists and isn’t a link; left it alone") }
            if (try? fileManager.destinationOfSymbolicLink(atPath: path)) == target.path { return .alreadyLinked }
            replacing = true
        }
        do {
            try fileManager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            if replacing { try fileManager.removeItem(atPath: path) }
            try fileManager.createSymbolicLink(atPath: path, withDestinationPath: target.path)
            return replacing ? .replacedLink : .created
        } catch {
            return .refused("Couldn’t create \(path): \(error.localizedDescription)")
        }
    }
}
