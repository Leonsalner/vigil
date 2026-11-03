import AppKit
import Foundation
import Testing
import VigilCLICore
@testable import Vigil

private func tempDir() throws -> URL {
    let dir = URL(fileURLWithPath: "/tmp/vigil-cmdtool-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite("Command-line tool install")
struct CommandLineToolTests {
    @Test("A dangling link at the target is replaced")
    func danglingLink() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent(".local/bin/vigil")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: dir.appendingPathComponent("gone/vigil").path)
        let target = dir.appendingPathComponent("Helpers/vigil")
        #expect(CLIPathLink.link(target: target, at: link) == .replacedLink)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
    }

    @Test("A file where ~/.local should be is reported, not touched")
    func fileInTheWay() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let blocker = dir.appendingPathComponent(".local")
        try Data("mine".utf8).write(to: blocker)
        guard case .refused = CLIPathLink.link(target: dir.appendingPathComponent("vigil"), at: blocker.appendingPathComponent("bin/vigil")) else {
            Issue.record("expected a refusal"); return
        }
        #expect(try String(contentsOf: blocker, encoding: .utf8) == "mine")
    }

    @Test("Unreadable caches give no report")
    func badCaches() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("last-usage.json")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(CachedLimits.report(cacheURL: url, now: now, t3Instances: nil) == nil)
        for body in ["", "not json", "{\"version\":2,\"accounts\":{}}", "{\"version\":1,\"accounts\":{}}"] {
            try Data(body.utf8).write(to: url)
            #expect(CachedLimits.report(cacheURL: url, now: now, t3Instances: nil) == nil, "\(body)")
        }
    }

    @MainActor
    @Test("The confirmation says an existing link is replaced")
    func alertWording() {
        let text = AddToPathConfirmation.makeAlert(target: URL(fileURLWithPath: "/x/vigil")).informativeText
        #expect(text.contains("link") && text.contains("replaced"))
        #expect(!text.contains("never replaced"))
    }

    @MainActor
    @Test("Escape in the Add to PATH alert cancels; Return and other windows pass through")
    func escapeCancels() throws {
        let alert = AddToPathConfirmation.makeAlert(target: URL(fileURLWithPath: "/x/vigil"))
        #expect(alert.buttons.first?.title == "Cancel" && alert.buttons.first?.keyEquivalent == "\r")
        var stops = 0
        let handler = AddToPathConfirmation.escapeHandler(window: alert.window) { stops += 1 }
        func key(_ code: UInt16, window: Int) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window,
                                          context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        }
        let own = alert.window.windowNumber
        #expect(handler(try key(36, window: own)) != nil && stops == 0)
        #expect(handler(try key(53, window: own + 1)) != nil && stops == 0)
        #expect(handler(try key(53, window: own)) == nil && stops == 1)
    }
}
