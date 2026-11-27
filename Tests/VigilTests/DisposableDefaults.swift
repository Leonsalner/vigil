import Foundation

/// Test-only defaults suites. An absolute-path suite name keeps the plist in the temp folder,
/// so tests never leave files in ~/Library/Preferences (macOS rewrites an empty one there
/// even after removePersistentDomain).
enum DisposableDefaults {
    static func suite(_ label: String) -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("com.leon.vigil.\(label).\(UUID().uuidString)").path
    }

    static func remove(_ suite: String) {
        precondition(suite.hasPrefix(FileManager.default.temporaryDirectory.path), "only temp-folder suites")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(atPath: suite + ".plist")
    }
}
