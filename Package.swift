// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "vigil",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Vigil", targets: ["VigilApp"]),
        // Gives Xcode a library scheme to host SwiftUI previews.
        .library(name: "VigilKit", targets: ["Vigil"]),
        // The agent CLI. Not named "vigil": the filesystem is case-insensitive and "Vigil" exists.
        .executable(name: "vigil-cli", targets: ["VigilCLI"]),
    ],
    targets: [
        // App code lives in a library target so Xcode previews can render it; executable
        // targets cannot be previewed from a package.
        .target(
            name: "Vigil",
            dependencies: ["VigilCLICore"],
            path: "Sources/Vigil"
        ),
        // The CLI's protocol, socket and formatting; Foundation only, shared with the app.
        .target(
            name: "VigilCLICore",
            path: "Sources/VigilCLICore"
        ),
        .executableTarget(
            name: "VigilCLI",
            dependencies: ["VigilCLICore"],
            path: "Sources/VigilCLI"
        ),
        .executableTarget(
            name: "VigilApp",
            dependencies: ["Vigil"],
            path: "Sources/VigilApp"
        ),
        .testTarget(
            name: "VigilTests",
            dependencies: ["Vigil", "VigilCLICore"],
            path: "Tests/VigilTests",
            swiftSettings: [
                .unsafeFlags([
                    "-F", "/Library/Developer/CommandLineTools/Library/Developer/Frameworks",
                    "-Xfrontend", "-disable-cross-import-overlays"
                ])
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-F", "/Library/Developer/CommandLineTools/Library/Developer/Frameworks",
                    "-Xlinker", "-rpath", "-Xlinker", "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
                ])
            ]
        ),
    ]
)
