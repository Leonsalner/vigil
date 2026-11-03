import AppKit
import SwiftUI
import Testing
@testable import Vigil

@MainActor
@Suite("Banked reset details")
struct BankedResetTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func parse(_ summary: Any) throws -> BankedResets? {
        let root: [String: Any] = [
            "rateLimits": ["primary": ["usedPercent": 80, "windowDurationMins": 300]],
            "rateLimitResetCredits": summary
        ]
        return try CodexUsageParser.snapshot(from: JSONSerialization.data(withJSONObject: root), receivedAt: now).bankedResets
    }

    @Test("All available entries survive missing or invalid expiry; known dates first, no credit IDs")
    func completeList() throws {
        let result = try #require(try parse(["availableCount": 8, "credits": [
            ["status": "available", "creditId": "not-retained", "expiresAt": now.timeIntervalSince1970 + 7_200],
            ["status": "available"],
            ["status": "available", "expiresAt": true],
            ["status": "available", "expiresAt": NSNull()],
            ["status": "available", "expiresAt": now.timeIntervalSince1970 - 1],
            ["status": "redeemed", "expiresAt": now.timeIntervalSince1970 - 10],
            ["status": "redeeming"], "bad"
        ]]))
        #expect(result.count == 8 && result.available.count == 5 && result.missingDetailCount == 3)
        #expect(result.available.map(\.expiry) == [now.addingTimeInterval(-1), now.addingTimeInterval(7_200), nil, nil, nil])
        #expect(result.soonestExpiry == now.addingTimeInterval(-1))
        let distant = Date(timeIntervalSince1970: 253_402_300_799)
        #expect(BankedResets(count: 2, available: [BankedReset(), BankedReset(expiry: distant)]).available.first?.expiry == distant)
        #expect(!String(describing: result).contains("not-retained"))
        #expect(BankedResetPresentation(summary: result, stale: false, age: 0, now: now).text == "8 · awaiting refresh")
    }

    @Test("Unknown, null, zero and capped counts stay authoritative without local decrement")
    func counts() throws {
        #expect(try parse(NSNull()) == nil)
        let capped = try #require(try parse(["availableCount": 4]))
        #expect(capped.available.isEmpty && capped.missingDetailCount == 4)
        let zero = try #require(try parse(["availableCount": 0, "credits": [["status": "available"]]]))
        #expect(zero.count == 0 && zero.available.count == 1 && zero.missingDetailCount == 0)
        #expect(BankedResetPresentation(summary: zero, stale: false, age: 0, now: now, atRiskLimits: ["Weekly"]).isHidden)
    }

    @Test("Fresh positive count escalates on risk, while expiry text wins")
    func escalation() {
        let noExpiry = BankedResets(count: 2)
        let p = BankedResetPresentation(summary: noExpiry, stale: false, age: 0, now: now, atRiskLimits: ["5 hours", "Weekly"])
        #expect(p.text == "2 · reset available" && p.isUrgent)
        #expect(p.help.contains("5 hours, Weekly"))
        let far = BankedResets(count: 2, soonestExpiry: now.addingTimeInterval(86_401))
        #expect(BankedResetPresentation(summary: far, stale: false, age: 0, now: now, atRiskLimits: ["Weekly"]).text == "2 · reset available")
        let soon = BankedResets(count: 2, soonestExpiry: now.addingTimeInterval(64_800))
        let expiring = BankedResetPresentation(summary: soon, stale: false, age: 0, now: now, atRiskLimits: ["Weekly"])
        #expect(expiring.text == "2 · 18h" && expiring.help.contains("Weekly"))
        let stale = BankedResetPresentation(summary: noExpiry, stale: true, age: 600, now: now, atRiskLimits: ["Weekly"])
        #expect(stale.text == "2" && !stale.isUrgent && stale.isDimmed && stale.help.contains("last known"))
        #expect(BankedResetPresentation(summary: nil, stale: false, age: nil, now: now, atRiskLimits: ["Weekly"]).text == "?")
    }

    @Test("Stale, reset-due and limit-reached windows cannot request escalation")
    func suppressedWindows() {
        for (used, fresh, reset) in [(80.0, false, 9_000.0), (80, true, 0), (100, true, 9_000)] {
            let window = UsageWindow(durationMinutes: 300, usedPercent: used, resetsAt: now.addingTimeInterval(reset), observedAt: now)
            let pace = QuotaPace(window: window, fresh: fresh, now: now)
            #expect(!pace.isAtRisk)
            let ticket = BankedResetPresentation(summary: BankedResets(count: 2), stale: false, age: 0, now: now,
                                                  atRiskLimits: pace.isAtRisk ? ["5 hours"] : [])
            #expect(ticket.text == "2" && !ticket.isUrgent)
        }
    }

    @Test("Reset list: count header, short date with relative expiry, orange under a day, full date in the tooltip")
    func resetRows() {
        #expect(BankedResetDetails.countText(BankedResets(count: 2)) == "2 banked resets")
        #expect(BankedResetDetails.countText(BankedResets(count: 1)) == "1 banked reset")
        #expect(BankedResetDetails.countText(nil) == "Banked resets")
        let far = BankedResetDetails.row(BankedReset(expiry: now.addingTimeInterval(2 * 86_400 + 3_600)), now: now)
        #expect(far.relative == "in 2d" && !far.urgent && far.help.hasPrefix("Expires ") && !far.date.isEmpty)
        let soon = BankedResetDetails.row(BankedReset(expiry: now.addingTimeInterval(5 * 3_600)), now: now)
        #expect(soon.relative == "in 5h" && soon.urgent)
        let due = BankedResetDetails.row(BankedReset(expiry: now.addingTimeInterval(-60)), now: now)
        #expect(due.relative == "due" && due.urgent && due.help.hasSuffix("awaiting refresh"))
        let unknown = BankedResetDetails.row(BankedReset(), now: now)
        #expect(unknown.date == "Expiry not reported" && unknown.relative == nil)
    }

    @Test("Inert light/dark ticket escalation and scrollable reset/pace details fit")
    func layouts() throws {
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/pace-forecasts")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let summary = BankedResets(count: 14, available: [BankedReset(expiry: now.addingTimeInterval(172_800))] + Array(repeating: BankedReset(), count: 10))
        for scheme in [ColorScheme.light, .dark] {
            let header = UsageAccountHeader(name: "Codex · Long nickname for the account", isRefreshing: false,
                                            bankedResets: summary, showsBankedResets: true, bankedAge: 60, now: now,
                                            ticketSlot: "codex2", atRiskLimits: ["Weekly"])
            let content = header.frame(width: PanelView.width - 32).padding(16)
                .environment(\.colorScheme, scheme).background(scheme == .dark ? Color(white: 0.12) : Color.white)
            try save(ImageRenderer(content: content), to: output.appendingPathComponent("ticket-\(scheme).png"))
            let details = BankedResetDetails(name: "codex2", summary: summary, stale: false, age: 60, now: now, atRiskLimits: ["Weekly"])
                .environment(\.colorScheme, scheme).background(scheme == .dark ? Color(white: 0.12) : Color.white)
            #expect(try clarityHostedPNG(details, size: CGSize(width: 280, height: 310),
                                         name: "pace-reset-details-\(scheme)") == CGSize(width: 280, height: 310))
            let window = UsageWindow(durationMinutes: 10_080, usedPercent: 30, resetsAt: now.addingTimeInterval(302_400), observedAt: now)
            let evidence = QuotaPace.Evidence(recent: [.init(used: 5, at: now.addingTimeInterval(-86_400)), .init(used: 30, at: now)])
            let pace = QuotaPaceDetails(window: window, pace: QuotaPace(window: window, fresh: true, now: now, evidence: evidence), now: now)
                .environment(\.colorScheme, scheme).background(scheme == .dark ? Color(white: 0.12) : Color.white)
            #expect(try clarityHostedPNG(pace, size: CGSize(width: 320, height: 310),
                                         name: "pace-details-\(scheme)") == CGSize(width: 320, height: 310))
        }
    }

    private func save<Content: View>(_ renderer: ImageRenderer<Content>, to path: URL) throws {
        let image = try #require(renderer.nsImage)
        let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: path)
    }
}
