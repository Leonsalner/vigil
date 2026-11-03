import Foundation
import AppKit
import SwiftUI
import Testing
@testable import Vigil
import VigilCLICore

/// LF1 presentation: one learned line in the popup, the same result in CLI text and JSON.
@MainActor
@Suite("Learned forecast presentation")
struct LearnedForecastPresentationTests {
    nonisolated static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let reset = now.addingTimeInterval(9_000)
    static let key = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)

    static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE HH:mm"
        return formatter.string(from: date)
    }

    let usual = LearnedForecast(state: .ready(projectedUsed: 78.4, low: 70.2, high: 85.1, runsOutAt: nil),
                                observedAt: now, targetAt: reset, historyDays: 40)
    let runsOut = LearnedForecast(state: .ready(projectedUsed: 100, low: 92, high: 100, runsOutAt: now.addingTimeInterval(7_200)),
                                  observedAt: now, targetAt: reset, historyDays: 40)
    let learning = LearnedForecast(state: .learning, observedAt: now, targetAt: reset, historyDays: 12)

    @Test("Popup line: usual end with range, likely run-out, learning days")
    func popupText() {
        #expect(usual.text == "Usually ends ~78% · range 70–85%")
        let parts = Self.clock(Self.now.addingTimeInterval(7_200)).split(separator: " ")
        #expect(runsOut.text == "Likely runs out \(parts[0]) ~\(parts[1])")
        #expect(learning.text == "Learning · 12 days")
        #expect(LearnedForecast(state: .learning, observedAt: Self.now, targetAt: Self.reset, historyDays: 1).text == "Learning · 1 day")
        #expect(usual.help.contains("not a guarantee") && learning.help.contains("beaten the projections above"))
    }

    func report(_ learned: LearnedForecast?) -> LimitsReport {
        let window = WindowLimits(kind: "fiveHour", usedPercent: 40, windowMinutes: 300, resetsAt: Self.reset, observedAt: Self.now,
                                  learnedForecast: learned?.info)
        return LimitsReport(vigilRunning: true, generatedAt: Self.now, accounts: [.init(id: "codex", status: .fresh, windows: [window])])
    }

    @Test("CLI: compact suffix only when ready, a learned line under --full, JSON round-trips the same result")
    func cliText() throws {
        let compact = { (learned: LearnedForecast?) in CLIText.limits(self.report(learned), now: Self.now) }
        let full = { (learned: LearnedForecast?) in CLIText.limits(self.report(learned), now: Self.now, full: true) }
        #expect(compact(usual) == "codex · fresh\n  5h 40% used · usually ~78% · resets in 2h 30m\n")
        let out = Self.clock(Self.now.addingTimeInterval(7_200))
        #expect(compact(runsOut) == "codex · fresh\n  5h 40% used · likely out ~\(out) · resets in 2h 30m\n")
        #expect(compact(learning) == compact(nil), "nothing while learning")
        #expect(full(usual) == "codex · fresh\n  5h 40% used · resets in 2h 30m\n    learned: usually ends ~78% · range 70–85%\n")
        #expect(full(runsOut).hasSuffix("    learned: likely runs out ~\(out) · range 92–100%\n"))
        #expect(full(learning).hasSuffix("    learned: learning · 12 days\n"))
        #expect(!full(nil).contains("learned"))
        print("LEARNED EXAMPLE:\n" + compact(usual) + compact(runsOut) + full(usual) + full(runsOut) + full(learning))

        let data = try CLIJSON.encoder().encode(report(usual))
        let decoded = try CLIJSON.decoder.decode(LimitsReport.self, from: data)
        let info = try #require(decoded.accounts[0].windows[0].learnedForecast)
        #expect(info == usual.info && info.state == .ready && info.method == "rhythm-v1")
        #expect(info.projectedUsedPercent == 78.4 && info.rangeLowPercent == 70.2 && info.rangeHighPercent == 85.1 && info.runsOutAt == nil)
        #expect(info.observedAt == Self.now && info.targetAt == Self.reset && info.historyDays == 40)
        let object = try #require(JSONSerialization.jsonObject(with: try CLIJSON.encoder().encode(learning.info)) as? [String: Any])
        #expect(Set(object.keys) == ["state", "method", "observedAt", "targetAt", "historyDays"], "learning carries no numbers or identity")
        let old = #"{"kind":"weekly","usedPercent":64,"windowMinutes":10080,"observedAt":"2027-01-15T08:00:00Z"}"#
        #expect(try CLIJSON.decoder.decode(WindowLimits.self, from: Data(old.utf8)).learnedForecast == nil)
    }

    @Test("Popup item: only a fresh reading, only its own result, hidden when off, deleted or reset")
    func itemGating() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lf1-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = UsageHistory(directory: directory, now: { Self.now })
        let forecaster = QuotaForecaster(usage: usage, now: { Self.now })
        forecaster.results[Self.key] = usual
        func item(observed: Date = Self.now, reset: Date = Self.reset, retained: TimeInterval? = nil, now: Date = Self.now) -> QuotaPaceDetailItem {
            let window = UsageWindow(durationMinutes: 300, usedPercent: 40, resetsAt: reset, observedAt: observed)
            return QuotaPaceDetailItem(provider: "codex", slot: "codex",
                                       item: UsageWindowItem(id: "5h", label: "5h", window: window, retainedAge: retained, modelID: nil),
                                       now: now, evidence: .init(), forecaster: forecaster)
        }
        #expect(item().learned == usual)
        #expect(item(now: Self.reset).learned == nil, "reset passed before the next probe: pace reads Reset due")
        #expect(item(observed: Self.now.addingTimeInterval(0.6)).learned == usual, "sub-second observation time")
        #expect(item(observed: Self.now.addingTimeInterval(300)).learned == nil, "a newer reading than the forecast")
        #expect(item(reset: Self.reset.addingTimeInterval(18_000)).learned == nil, "a different reset")
        #expect(item(retained: 600).learned == nil, "retained window")
        usage.isEnabled = false
        #expect(item().learned == nil)
        usage.isEnabled = true
        usage.deleteAll()
        #expect(item().learned == nil)
        #expect(QuotaPaceDetailItem(provider: "codex", slot: "codex",
                                    item: UsageWindowItem(id: "5h", label: "5h", window: item().item.window, retainedAge: nil, modelID: nil),
                                    now: Self.now, evidence: .init()).learned == nil)
    }

    @Test("Claude account popup entries use their own learned results for 5 hours, Weekly and Fable")
    func claudePopupResults() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lf1-claude-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = UsageHistory(directory: directory, now: { Self.now })
        let forecaster = QuotaForecaster(usage: usage, now: { Self.now })
        let history = QuotaHistory(fileURL: directory.appendingPathComponent("quota-history.json"), now: { Self.now },
                                   usage: usage, forecaster: forecaster)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let reset = formatter.string(from: Self.reset.addingTimeInterval(0.491))
        let payload: [String: Any] = ["rate_limits_available": true, "subscription_type": "max", "rate_limits": [
            "five_hour": ["utilization": 20, "resets_at": reset],
            "seven_day": ["utilization": 40, "resets_at": reset],
            "model_scoped": [["display_name": "Fable", "utilization": 30, "resets_at": reset]],
        ]]
        for account in ClaudeAccountID.allCases {
            let reading = try ClaudeUsageParser.reading(from: payload, account: .init(apiProvider: "firstParty"),
                                                        receivedAt: Self.now.addingTimeInterval(0.272447))
            let store = ClaudeUsageStore(account: account, clock: { ContinuousClock.now }, wallClock: { Self.now },
                                         probe: { reading }, history: history)
            store.setEnabled(true)
            store.start(scheduleTimer: false)
            defer { store.stop() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while store.row.isRefreshing && ContinuousClock.now < deadline { await Task.yield() }
            #expect(store.row.snapshot != nil && !store.row.isRefreshing)
            await forecaster.settle()
            let block = ClaudeAccountBlock(store: store, modelLimits: .fullBars, name: account.rawValue, now: Self.now)
            let entries = block.entries
            #expect(entries.map(\.key) == [
                QuotaKey(provider: "claude", slot: account.rawValue, durationMinutes: 300),
                QuotaKey(provider: "claude", slot: account.rawValue, durationMinutes: 10_080),
                QuotaKey(provider: "claude", slot: account.rawValue, durationMinutes: 10_080, modelID: "fable"),
            ])
            for entry in entries {
                #expect(entry.forecaster === forecaster)
                let result = try #require(entry.learned)
                #expect(result.text == "Learning · 0 days")
                let host = NSHostingView(rootView: QuotaAccountDetails(name: account.rawValue, provider: .claude, entries: entries,
                                                                       selection: .constant(.quota(entry.key)), now: Self.now))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host
                defer { window.contentView = nil }
                func height() -> CGFloat {
                    for _ in 0..<12 {
                        host.frame.size = host.fittingSize
                        host.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    }
                    return host.fittingSize.height
                }
                let withLearned = height()
                let saved = forecaster.results
                forecaster.results = [:]
                let withoutLearned = height()
                #expect(withLearned - withoutLearned >= 30, "The learned section is visible on \(entry.key)")
                forecaster.results = saved
                #expect(height() >= withLearned - 0.5, "A result arriving while open restores the learned section")
            }
        }
    }
}
