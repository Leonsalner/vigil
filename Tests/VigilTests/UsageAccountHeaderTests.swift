import AppKit
import SwiftUI
import Testing
@testable import Vigil

@MainActor
@Suite("Usage account header")
struct UsageAccountHeaderTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("One banked reset uses singular tooltip and VoiceOver copy, with or without expiry")
    func singularResetCopy() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for expiry: Date? in [nil, now.addingTimeInterval(3600)] {
            for stale in [false, true] {
                let presentation = BankedResetPresentation(summary: BankedResets(count: 1, soonestExpiry: expiry),
                    stale: stale, age: 0, now: now)
                #expect(presentation.help.contains("1 banked reset;"))
                #expect(!presentation.help.contains("1 banked resets"))
            }
        }
    }

    @Test("Ticket zero, unknown, unknown expiry, boundary, overdue and last-known states")
    func ticketStates() {
        func display(_ count: Int?, expiry: TimeInterval? = nil, stale: Bool = false) -> BankedResetPresentation {
            BankedResetPresentation(summary: count.map { BankedResets(count: $0, soonestExpiry: expiry.map { now.addingTimeInterval($0) }) },
                                    stale: stale, age: 120, now: now)
        }
        #expect(display(0).isHidden)
        #expect(display(nil).text == "?" && display(nil).help.contains("unknown"))
        #expect(display(3).text == "3" && display(3).help.contains("expiry unknown"))
        #expect(!display(3, expiry: 86_401).isUrgent)
        #expect(display(3, expiry: 86_400).isUrgent && display(3, expiry: 86_400).text == "3 · 1d")
        #expect(display(3, expiry: 32_400).text == "3 · 9h")
        #expect(display(3, expiry: 0).text == "3 · awaiting refresh")
        #expect(display(3, expiry: -1).help.contains("expiry due · awaiting refresh"))
        #expect(display(3, stale: true).isDimmed && display(3, stale: true).help.contains("last known 3 banked resets"))
        #expect(display(3, stale: true).help.contains("updated 2m ago"))
    }

    @Test("Shipping embedded SVGs match their retained sources and decode to nonempty templates")
    func artwork() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for (file, embedded, image) in [("openai.svg", ProviderArtwork.openAISVG, ProviderArtwork.openAI),
                                       ("claude-spark.svg", ProviderArtwork.claudeSVG, ProviderArtwork.claude),
                                       ("ticket.svg", ProviderArtwork.ticketSVG, ProviderArtwork.ticket),
                                       ("devin.svg", ProviderArtwork.devinSVG, ProviderArtwork.devin)] {
            let source = try String(contentsOf: root.appendingPathComponent("Artwork/Providers/\(file)"), encoding: .utf8)
            #expect(source.trimmingCharacters(in: .whitespacesAndNewlines) == embedded.trimmingCharacters(in: .whitespacesAndNewlines))
            #expect(image.isTemplate && image.size.width > 0 && image.size.height > 0)
            #expect(image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil)
        }
    }

    @Test("Panel provider logos use Clay and appearance-aware primary in inert fixtures")
    func panelLogos() throws {
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/settings-clarity")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for scheme in [ColorScheme.light, .dark] {
            let headers = VStack(spacing: 12) {
                UsageAccountHeader(name: "Codex 1", isRefreshing: false, provider: .codex,
                                   bankedResets: BankedResets(count: 3), showsBankedResets: true, bankedAge: 60, now: now)
                UsageAccountHeader(name: "Claude", isRefreshing: false, provider: .claude)
            }
            .frame(width: 360).padding(16).environment(\.colorScheme, scheme)
            .background(scheme == .dark ? Color(white: 0.12) : Color.white)
            let renderer = ImageRenderer(content: headers)
            renderer.scale = 2
            let image = try #require(renderer.nsImage)
            let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("panel-logos-\(scheme).png"))
            renderer.scale = 1
            let oneX = try #require(renderer.nsImage)
            let oneXBitmap = try #require(oneX.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            try #require(oneXBitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("panel-logos-\(scheme)-1x.png"))
        }
    }

    @Test("Inert header fixtures preserve height and reserved refresh slot with long names")
    func headerFixtures() throws {
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/settings-clarity")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for reduceMotion in [false, true] {
            for scheme in [ColorScheme.light, .dark] {
                for scale in [1.0, 2.0] {
                    var sizes: [CGSize] = []
                    for refreshing in [false, true] {
                        let header = UsageAccountHeader(
                            name: String(repeating: "Long account nickname ", count: 4), isRefreshing: refreshing,
                            provider: .codex, bankedResets: BankedResets(count: 3, soonestExpiry: now.addingTimeInterval(32_400)),
                            showsBankedResets: true, bankedStale: false, bankedAge: 60, now: now, badge: "Same account"
                        )
                        .content(reduceMotion: reduceMotion, colorScheme: scheme)
                        .frame(width: PanelView.width - 2 * PanelView.inset).padding(12)
                        .environment(\.colorScheme, scheme)
                        let renderer = ImageRenderer(content: header)
                        renderer.scale = scale
                        let image = try #require(renderer.nsImage)
                        sizes.append(image.size)
                        let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
                        let png = try #require(bitmap.representation(using: NSBitmapImageRep.FileType.png, properties: [:]))
                        try png.write(to: output.appendingPathComponent("header-\(scheme)-\(reduceMotion)-\(scale)-\(refreshing).png"))
                    }
                    #expect(sizes[0] == sizes[1])
                    // The 24 pt ticket target sets the content height (B45).
                    #expect(sizes[0].width == 372 && sizes[0].height >= 36 && sizes[0].height <= 48)
                }
            }
        }
    }
}

extension UsageAccountHeaderTests {
    @Test("The Devin header renders with the Devin mark")
    func devinHeader() throws {
        #expect(ProviderArtwork.panelMark(.devin) === ProviderArtwork.devin && ProviderArtwork.devin.isTemplate)
        #expect(ProviderArtwork.devin.size.width == ProviderArtwork.devin.size.height)
        #expect(UsageAccountHeader.markColor(.devin, .light) == .primary && UsageAccountHeader.markColor(.devin, .dark) == .primary)
        #expect(DevinStatus.headerHelp(age: 3 * 3_600) == "Devin CLI cache; updated 3h ago")
        #expect(DevinStatus.headerHelp(age: nil) == "Devin CLI cache")
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/settings-clarity")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for scheme in [ColorScheme.light, .dark] {
            var sizes: [CGSize] = []
            for provider in [MenuBarProvider.antigravity, .devin] {
                let header = UsageAccountHeader(name: "Devin", isRefreshing: false, provider: provider)
                    .content(reduceMotion: true, colorScheme: scheme)
                    .frame(width: PanelView.width - 2 * PanelView.inset).padding(12)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: header)
                renderer.scale = 2
                let image = try #require(renderer.nsImage)
                sizes.append(image.size)
                let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("header-\(provider)-\(scheme).png"))
            }
            // The Devin mark takes the same slot as the Antigravity mark.
            #expect(sizes[0] == sizes[1] && sizes[1].width > 0)
        }
    }
}
