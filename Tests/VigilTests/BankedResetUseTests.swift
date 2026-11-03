import AppKit
import SwiftUI
import Testing
@testable import Vigil

/// Records every reset request; `hold` keeps the operation running until released. Never touches a provider.
actor InertResetUse {
    private(set) var requests: [CodexResetRequest] = []
    private var reports: [CodexResetReport]
    private var held: CheckedContinuation<CodexResetReport, Never>?
    private let hold: Bool

    init(_ reports: [CodexResetReport] = [], hold: Bool = false) {
        self.reports = reports
        self.hold = hold
    }

    func use(_ request: CodexResetRequest) async -> CodexResetReport {
        requests.append(request)
        let report = reports.isEmpty ? CodexResetReport(outcome: .unknown) : reports.removeFirst()
        guard hold else { return report }
        return await withCheckedContinuation { held = $0 }
    }

    func release(_ report: CodexResetReport) { held?.resume(returning: report); held = nil }
}

actor ResetProbeCounter {
    private(set) var count = 0
    func read(_ account: CodexAccountID) async throws -> CodexUsageSnapshot {
        count += 1
        throw CodexUsageError.timedOut
    }
}

@MainActor
@Suite("Banked reset use")
struct BankedResetUseTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func snapshot(_ resets: BankedResets?, used: Double = 0, accountID: String? = "acct-a", at date: Date? = nil) -> CodexUsageSnapshot {
        let at = date ?? now
        return CodexUsageSnapshot(limitID: "codex",
                                  fiveHour: UsageWindow(durationMinutes: 300, usedPercent: used, resetsAt: at.addingTimeInterval(3_600), observedAt: at),
                                  weekly: nil, accountID: accountID, receivedAt: at, bankedResets: resets)
    }

    func resets(_ count: Int = 2) -> BankedResets {
        BankedResets(count: count, available: [BankedReset(expiry: now.addingTimeInterval(9_000), id: "cr-late"),
                                               BankedReset(expiry: now.addingTimeInterval(3_000), id: "cr-soon")])
    }

    func store(_ fake: InertResetUse, probe: ResetProbeCounter = ResetProbeCounter(), seed: CodexUsageSnapshot?, age: TimeInterval = 0) -> CodexUsageStore {
        let store = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: { [now] in now },
                                    probe: { try await probe.read($0) }, resetUse: { await fake.use($0) })
        store.seedForPreview(.codex, snapshot: seed, age: age)
        return store
    }

    func settle() async { for _ in 0..<20 { await Task.yield() } }

    func parse(_ credits: [Any], count: Int) throws -> BankedResets? {
        let root: [String: Any] = ["rateLimits": ["primary": ["usedPercent": 1, "windowDurationMins": 300]],
                                   "rateLimitResetCredits": ["availableCount": count, "credits": credits]]
        return try CodexUsageParser.snapshot(from: JSONSerialization.data(withJSONObject: root), receivedAt: now).bankedResets
    }

    // MARK: - Parser and selection

    @Test("Detail id is retained in memory, malformed ids dropped, and never appears in text")
    func parserIDs() throws {
        let t = now.timeIntervalSince1970
        let result = try #require(try parse([
            ["status": "available", "id": "cr-b", "expiresAt": t + 600],
            ["status": "available", "id": "  ", "expiresAt": t + 600],
            ["status": "available", "id": 7],
            ["status": "available", "id": "cr-a", "expiresAt": t + 60],
            ["status": "redeemed", "id": "cr-used", "expiresAt": t + 1],
            ["status": "available", "id": "cr-unknown"]
        ], count: 4))
        #expect(result.available.map(\.id) == ["cr-a", "cr-b", nil, nil, "cr-unknown"])
        #expect(result.nextToUse?.id == "cr-a")
        let text = String(describing: result) + String(reflecting: result) + "\(result.available)"
            + BankedResetPresentation(summary: result, stale: false, age: 0, now: now).help
        #expect(!text.contains("cr-"))
    }

    @Test("Soonest reported entry wins even without an id; ties keep source order; count-only or zero has no target")
    func selection() {
        let soonNoID = BankedResets(count: 3, available: [BankedReset(expiry: now.addingTimeInterval(500), id: "cr-later"),
                                                          BankedReset(expiry: now.addingTimeInterval(100))])
        #expect(soonNoID.nextToUse?.id == nil && soonNoID.nextToUse?.expiry == now.addingTimeInterval(100))
        let tie = BankedResets(count: 2, available: [BankedReset(expiry: now, id: "first"), BankedReset(expiry: now, id: "second")])
        #expect(tie.nextToUse?.id == "first")
        let due = BankedResets(count: 2, available: [BankedReset(id: "unknown"), BankedReset(expiry: now.addingTimeInterval(-5), id: "due")])
        #expect(due.nextToUse?.id == "due" && due.count == 2)
        #expect(BankedResets(count: 4).nextToUse == nil)
        #expect(BankedResets(count: 0, available: [BankedReset(id: "x")]).nextToUse == nil)
    }

    // MARK: - Availability and store

    @Test("Use is offered at 0% and with stale data; unknown, zero and previous-account show none")
    func availability() async {
        let fake = InertResetUse()
        let fresh = store(fake, seed: snapshot(resets(), used: 0))
        guard case .available(let request) = fresh.resetAvailability(.codex) else { Issue.record("expected available"); return }
        #expect(request.creditID == "cr-soon" && request.expectedIdentity == "id:acct-a" && request.expiry == now.addingTimeInterval(3_000))
        #expect(fresh.resetAvailability(.codex2) == .hidden)

        let stale = store(fake, seed: snapshot(resets(), used: 97), age: 7_200)
        #expect(stale.isAccountStale(.codex))
        if case .available = stale.resetAvailability(.codex) {} else { Issue.record("stale data must still offer use") }

        #expect(store(fake, seed: snapshot(nil)).resetAvailability(.codex) == .hidden)
        #expect(store(fake, seed: snapshot(BankedResets(count: 0))).resetAvailability(.codex) == .hidden)
        let countOnly = store(fake, seed: snapshot(BankedResets(count: 3)))
        if case .available(let r) = countOnly.resetAvailability(.codex) { #expect(r.providerChooses) } else { Issue.record("count-only") }

        let previous = store(fake, seed: snapshot(resets()))
        previous.seedForPreview(.codex, snapshot: snapshot(resets(), accountID: "acct-b"))
        #expect(previous.row(for: .codex).previousAccount && previous.resetAvailability(.codex) == .hidden)

        let anonymous = store(fake, seed: snapshot(resets(), accountID: nil))
        #expect(anonymous.resetAvailability(.codex) == .disabled("Account identity not reported"))
        let quitting = store(fake, seed: snapshot(resets()))
        quitting.stopForTermination()
        #expect(quitting.resetAvailability(.codex) == .disabled("Vigil is quitting"))
        let sent = await fake.requests
        #expect(sent.isEmpty)
    }

    @Test("Ordinary refresh, panel close and timers never consume")
    func noMutationFromReads() async {
        let fake = InertResetUse()
        let probe = ResetProbeCounter()
        let store = store(fake, probe: probe, seed: snapshot(resets()), age: 60)
        store.refreshAll(); store.handleWake(); store.clearResetResults(); await settle()
        let probes = await probe.count, sent = await fake.requests
        #expect(probes >= 1 && sent.isEmpty)
    }

    @Test("One operation at a time across accounts; the slot's ordinary refresh cannot overlap; other accounts refresh")
    func serialization() async throws {
        let fake = InertResetUse(hold: true)
        let probe = ResetProbeCounter()
        let store = store(fake, probe: probe, seed: snapshot(resets()), age: 60)
        store.seedForPreview(.codex2, snapshot: snapshot(resets()), age: 60) // same account in both slots
        guard case .available(let a) = store.resetAvailability(.codex), case .available(let b) = store.resetAvailability(.codex2) else {
            Issue.record("expected available"); return
        }
        #expect(store.useReset(a))
        #expect(!store.useReset(a)) // double click
        #expect(!store.useReset(b)) // duplicate slot reporting the same account
        #expect(store.resetStatus[.codex] == .running && store.resetStatus[.codex2]?.report?.outcome == .notSent(.busy))
        #expect(store.resetAvailability(.codex) == .disabled("A reset is already in progress"))
        #expect(!store.refresh(account: .codex) && store.row(for: .codex).isRefreshing)
        #expect(store.refresh(account: .codex2))
        await settle()
        let sent = await fake.requests, probes = await probe.count
        #expect(sent.count == 1 && probes == 1)
        store.clearResetResults()
        #expect(store.resetStatus[.codex] == .running) // in flight is never cleared
        await fake.release(CodexResetReport(outcome: .reset, reading: snapshot(resets(1), used: 0, at: now.addingTimeInterval(5))))
        await settle()
        #expect(store.resetStatus[.codex]?.report?.statusText == "Reset used" && !store.row(for: .codex).isRefreshing)
        #expect(store.row(for: .codex).snapshot?.bankedResets?.count == 1)
    }

    @Test("An account's on/off switch locks only while its banked reset is running")
    func switchLock() async {
        let fake = InertResetUse(hold: true)
        let store = store(fake, seed: snapshot(resets()))
        #expect(store.accountSwitchLock(.codex) == nil)
        guard case .available(let request) = store.resetAvailability(.codex) else { Issue.record("expected available"); return }
        #expect(store.useReset(request))
        #expect(store.accountSwitchLock(.codex) == "A banked reset is running")
        #expect(store.accountSwitchLock(.codex2) == nil)
        await settle()
        await fake.release(CodexResetReport(outcome: .unknown))
        await settle()
        #expect(store.resetStatus[.codex]?.report != nil && store.accountSwitchLock(.codex) == nil)
    }

    @Test("A target that changed while confirming is not sent")
    func confirmationTimeChange() async {
        let fake = InertResetUse()
        let store = store(fake, seed: snapshot(resets()))
        guard case .available(let confirmed) = store.resetAvailability(.codex) else { Issue.record("expected available"); return }
        store.seedForPreview(.codex, snapshot: snapshot(BankedResets(count: 1, available: [BankedReset(expiry: now, id: "cr-other")])))
        #expect(!store.useReset(confirmed))
        store.seedForPreview(.codex, snapshot: snapshot(BankedResets(count: 0)))
        #expect(!store.useReset(confirmed))
        await settle()
        let sent = await fake.requests
        #expect(store.resetStatus[.codex]?.report?.outcome == .targetChanged && sent.isEmpty)
    }

    @Test("Results clear on panel close except unknown, which stays until the next use and survives a hidden ticket")
    func resultLifetime() async {
        let used = snapshot(BankedResets(count: 0), at: now.addingTimeInterval(5))
        let fake = InertResetUse([CodexResetReport(outcome: .reset, reading: used), CodexResetReport(outcome: .unknown)])
        let store = store(fake, seed: snapshot(BankedResets(count: 1, available: [BankedReset(expiry: now, id: "cr-1")])))
        guard case .available(let first) = store.resetAvailability(.codex) else { Issue.record("expected available"); return }
        store.useReset(first); await settle()
        #expect(store.resetAvailability(.codex) == .hidden) // last credit used: ticket hidden, status kept
        #expect(store.resetStatus[.codex]?.report?.isSuccess == true)
        store.clearResetResults()
        #expect(store.resetStatus[.codex] == nil)

        store.seedForPreview(.codex, snapshot: snapshot(resets()))
        guard case .available(let second) = store.resetAvailability(.codex) else { Issue.record("expected available"); return }
        store.useReset(second); await settle()
        store.clearResetResults()
        #expect(store.resetStatus[.codex]?.report?.statusText == "Reset result unknown; refresh to check")
        // A later lower reading is current data, not proof: the result stays unknown.
        store.seedForPreview(.codex, snapshot: snapshot(BankedResets(count: 1, available: [BankedReset(expiry: now, id: "cr-late")]), used: 0, at: now.addingTimeInterval(60)))
        #expect(store.resetStatus[.codex]?.report?.isUnknown == true)
        let sent = await fake.requests
        #expect(sent.count == 2)
    }

    @Test("A use rejected before sending keeps an earlier unknown result and its warning")
    func rejectionKeepsUnknown() async {
        let fake = InertResetUse([CodexResetReport(outcome: .unknown)])
        let probe = ResetProbeCounter()
        let store = store(fake, probe: probe, seed: snapshot(resets()), age: 60)
        guard case .available(let first) = store.resetAvailability(.codex) else { Issue.record("expected available"); return }
        store.useReset(first); await settle()
        #expect(store.resetStatus[.codex]?.report?.isUnknown == true)

        // Target changed while confirming: nothing sent, the unknown result stays.
        guard case .available(let confirmed) = store.resetAvailability(.codex) else { Issue.record("expected available"); return }
        store.seedForPreview(.codex, snapshot: snapshot(BankedResets(count: 1, available: [BankedReset(expiry: now, id: "cr-other")])), age: 60)
        #expect(!store.useReset(confirmed))
        #expect(store.resetStatus[.codex]?.report?.isUnknown == true)

        // A refresh started while confirming: busy, still unknown.
        guard case .available(let again) = store.resetAvailability(.codex) else { Issue.record("expected available"); return }
        #expect(store.refresh(account: .codex))
        #expect(!store.useReset(again))
        #expect(store.resetStatus[.codex]?.report?.isUnknown == true)
        await settle()
        let sent = await fake.requests
        #expect(sent.count == 1)
    }

    @Test("A failed post-use read keeps last values, marked last known; reports never show server text")
    func refreshFailureAndText() async {
        let fake = InertResetUse([CodexResetReport(outcome: .reset, refreshFailure: .timedOut)])
        let store = store(fake, seed: snapshot(resets(), used: 40))
        guard case .available(let request) = store.resetAvailability(.codex) else { Issue.record("expected available"); return }
        store.useReset(request); await settle()
        #expect(store.row(for: .codex).snapshot?.fiveHour?.usedPercent == 40 && store.isAccountStale(.codex))
        #expect(store.resetStatus[.codex]?.report?.statusText == "Reset applied; couldn’t refresh limits")
        let texts: [(CodexResetOutcome, String)] = [
            (.alreadyRedeemed, "This reset attempt was already applied"), (.nothingToReset, "No current limit window could be reset"),
            (.noCredit, "No reset available"), (.notSent(.loginRequired), "Reset wasn’t sent · Login required"),
            (.unsupported, "Not supported by this Codex"), (.unknown, "Reset result unknown; refresh to check")]
        for (outcome, text) in texts {
            #expect(CodexResetReport(outcome: outcome, reading: snapshot(nil)).statusText == text)
        }
        #expect(CodexResetReport(outcome: .noCredit, refreshFailure: .timedOut).statusText == "No reset available · couldn’t refresh limits")
    }

    @Test("Accepted fresh readings from a use go through the existing history path")
    func history() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-reset-history-\(UUID())/history.json")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let history = QuotaHistory(fileURL: path, now: { [now] in now })
        let fake = InertResetUse([CodexResetReport(outcome: .reset, reading: snapshot(resets(1), used: 0, at: now.addingTimeInterval(5))),
                                  CodexResetReport(outcome: .unknown)])
        let store = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: { [now] in now }, probe: { _ in throw CodexUsageError.timedOut },
                                    resetUse: { await fake.use($0) }, history: history)
        store.seedForPreview(.codex, snapshot: snapshot(resets(), used: 60))
        let key = QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)
        let before = history.samples(for: key).count
        guard case .available(let request) = store.resetAvailability(.codex) else { Issue.record("expected available"); return }
        store.useReset(request); await settle()
        #expect(history.samples(for: key).count == before + 1)
        guard case .available(let again) = store.resetAvailability(.codex) else { Issue.record("expected available"); return }
        store.useReset(again); await settle()
        #expect(history.samples(for: key).count == before + 1) // no reading, nothing recorded
        let stored = (try? String(contentsOf: path, encoding: .utf8)) ?? ""
        #expect(!stored.contains("cr-"))
    }

    // MARK: - Confirmation

    @Test("Confirmation: Cancel first and default, Use Reset destructive with no key; only the second button affirms")
    func confirmation() throws {
        let alert = ResetConfirmation.makeAlert(message: "m", informative: "i")
        #expect(alert.buttons.map(\.title) == ["Cancel", "Use Reset"])
        #expect(alert.buttons[0].keyEquivalent == "\r" && alert.buttons[1].keyEquivalent.isEmpty)
        #expect(alert.buttons[1].hasDestructiveAction && !alert.buttons[0].hasDestructiveAction)
        alert.layout()
        #expect(alert.window.defaultButtonCell === alert.buttons[0].cell && !alert.window.isVisible)
        for response in [NSApplication.ModalResponse.alertFirstButtonReturn, .alertThirdButtonReturn, .abort, .cancel, .stop, .continue] {
            #expect(!ResetConfirmation.isAffirmative(response))
        }
        #expect(ResetConfirmation.isAffirmative(.alertSecondButtonReturn))
        func key(_ code: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                          context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        }
        let escape = try key(53), enter = try key(36)
        #expect(ResetConfirmation.isEscape(escape) && !ResetConfirmation.isEscape(enter))
    }

    @Test("Confirmation text names account and slot, discloses provider choice and unknown results, never the id")
    func confirmationText() {
        let known = CodexResetRequest(account: .codex2, expectedIdentity: "id:a", creditID: "cr-secret", expiry: now)
        let text = ResetConfirmation.text(name: "Codex · Work", request: known, priorUnknown: false)
        #expect(text.message == "Use one reset?" && text.informative.contains("Codex · Work (codex2)"))
        #expect(text.informative.contains("can’t be undone") && !text.informative.contains("cr-secret"))
        let chosen = CodexResetRequest(account: .codex, expectedIdentity: "id:a", creditID: nil, expiry: nil)
        let other = ResetConfirmation.text(name: "codex", request: chosen, priorUnknown: true)
        #expect(other.informative.contains("Account: codex\n") && other.informative.contains("provider will choose"))
        #expect(other.informative.contains("unknown result"))
    }

    // MARK: - Presenter

    @Test("The ticket action sets the shared selection; one account host owns ticket and quotas")
    func presenter() {
        var selected: QuotaDetailSelection?
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let headerA = UsageAccountHeader(name: "codex", isRefreshing: false, bankedResets: resets(), showsBankedResets: true,
                                         ticketSlot: "codex", detailSelection: binding)
        let hostA = QuotaDetailSelection.accountPresented(provider: "codex", slot: "codex", selection: binding)
        let hostB = QuotaDetailSelection.accountPresented(provider: "codex", slot: "codex2", selection: binding)
        headerA.openTicket()
        #expect(selected == .ticket("codex") && hostA.wrappedValue && !hostB.wrappedValue)
        selected = .quota(QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300)) // ticket → quota, same host
        #expect(hostA.wrappedValue)
        headerA.openTicket() // quota → ticket
        #expect(hostA.wrappedValue && selected == .ticket("codex"))
        selected = .ticket("codex2") // account A → B
        hostA.wrappedValue = false // A's late close never clears B
        #expect(selected == .ticket("codex2") && hostB.wrappedValue)
        hostB.wrappedValue = false // Escape / outside
        #expect(selected == nil)
        #expect(!QuotaDetailSelection.ticket("claude").belongs(provider: "claude", slot: "claude"))
        let quota = QuotaDetailSelection.quota(QuotaKey(provider: "codex", slot: "codex", durationMinutes: 300))
        #expect(QuotaDetailSelection.retained(.ticket("codex"), provider: "codex", slot: "codex", available: []) == .ticket("codex"))
        #expect(quota.belongs(provider: "codex", slot: "codex") && !quota.belongs(provider: "codex", slot: "codex2"))
    }

    // MARK: - Inert captures

    @Test("Inert details footer and account status captures: available, disabled, running, unknown; light/dark, short height")
    func captures() throws {
        let long = BankedResets(count: 14, available: [BankedReset(expiry: now.addingTimeInterval(172_800), id: "x")] + Array(repeating: BankedReset(), count: 10))
        let request = CodexResetRequest(account: .codex2, expectedIdentity: "id:a", creditID: "x", expiry: nil)
        let states: [(String, CodexResetAvailability, CodexResetStatus?, CGFloat)] = [
            ("available", .available(request), nil, 310),
            ("disabled", .disabled("Refreshing; try again in a moment"), nil, 310),
            ("running", .disabled("A reset is already in progress"), .running, 310),
            ("unknown-short", .available(request), .finished(CodexResetReport(outcome: .unknown)), 200)
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, reset, status, height) in states {
                let view = BankedResetDetails(name: "Codex · Long nickname for the account", summary: long, stale: name == "disabled",
                                              age: 60, now: now, reset: reset, status: status, maxHeight: height)
                    .environment(\.colorScheme, scheme).background(scheme == .dark ? Color(white: 0.12) : Color.white)
                #expect(try clarityHostedPNG(view, size: CGSize(width: 280, height: height), name: "reset-use-\(name)-\(scheme)")
                        == CGSize(width: 280, height: height))
            }
            let fake = InertResetUse()
            let seeded = store(fake, seed: snapshot(resets()))
            seeded.seedForPreview(.codex2, snapshot: snapshot(resets()))
            let block = VStack(alignment: .leading, spacing: 16) {
                CodexAccountBlock(store: seeded, account: .codex, name: "Codex · Long nickname for the account", now: now)
                ResetStatusLine(status: .finished(CodexResetReport(outcome: .unknown)))
                ResetStatusLine(status: .finished(CodexResetReport(outcome: .reset, reading: snapshot(nil))))
            }
            .frame(width: PanelView.width - 2 * PanelView.inset).padding(16)
            .environment(\.colorScheme, scheme).background(scheme == .dark ? Color(white: 0.12) : Color.white)
            #expect(try clarityHostedPNG(block, size: CGSize(width: PanelView.width, height: 200), name: "reset-use-block-\(scheme)").width == PanelView.width)
        }
    }
}
