import AppKit
import SwiftUI
import Testing
@testable import Vigil

final class ClarityStorage: SettingsStorage {
    static func upgraded() -> ClarityStorage {
        let storage = ClarityStorage()
        storage.values["pollInterval"] = 2.0
        return storage
    }
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

final class ClarityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock().now
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> ContinuousClock.Instant { lock.withLock { instant } }
    func wall() -> Date { lock.withLock { date } }
    func advance(_ seconds: Int) { lock.withLock { instant += .seconds(seconds); date += Double(seconds) } }
}

@MainActor
final class ClarityRegistrar: HotKeyRegistering {
    func register(_ shortcut: PanelShortcut, action: @escaping @MainActor () -> Void) -> OSStatus { 0 }
    func unregister() {}
}

/// A notification client with a fixed permission; never the system center.
@MainActor
final class FixedNotificationClient: NotificationClient {
    var onClick: ((String?) -> Void)?
    var permission: NotificationPermission
    private(set) var authorizationRequests = 0
    init(_ permission: NotificationPermission) { self.permission = permission }
    func post(_ notification: VigilNotification) {}
    func removeDelivered(_ ids: [String]) {}
    func status() async -> NotificationPermission { permission }
    func requestAuthorization() async { authorizationRequests += 1 }
}

@MainActor
final class ClarityFixture {
    let clock = ClarityClock()
    let threads: ThreadStore
    let codex: CodexUsageStore
    let claude: ClaudeUsageStore
    let settings: SettingsStore
    let shortcut: PanelShortcutController
    let notificationClient = FixedNotificationClient(.notAllowedYet)
    let notificationAccess: NotificationAccess

    init(modelPercent: Double? = 72) {
        threads = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }))
        let clock = clock
        codex = CodexUsageStore(clock: clock.now, wallClock: clock.wall, probe: { _ in
            let at = clock.wall()
            return CodexUsageSnapshot(limitID: "codex", fiveHour: UsageWindow(durationMinutes: 300, usedPercent: 42,
                resetsAt: nil, observedAt: at), weekly: nil, receivedAt: at)
        }, homeCheck: { _ in true })
        claude = ClaudeUsageStore(clock: clock.now, wallClock: clock.wall, probe: {
            let at = clock.wall()
            func window(_ percent: Double, _ duration: Int) -> UsageWindow {
                UsageWindow(durationMinutes: duration, usedPercent: percent, resetsAt: at.addingTimeInterval(3600), observedAt: at)
            }
            return ClaudeUsageReading(fiveHour: .value(window(0, 300)), weekly: .value(window(18, 10080)),
                modelScoped: modelPercent.map { [ClaudeModelWindow(id: "spark", displayName: "Spark", window: window($0, 10080))] } ?? [],
                legacyModels: [:], account: ClaudeAccountInfo(), subscriptionType: nil, receivedAt: at, claudeVersion: nil)
        }, setupCheck: { .init(configExists: true, executableExists: true) })
        settings = SettingsStore(storage: ClarityStorage.upgraded(), threadStore: threads, codexStore: codex, claudeStore: claude)
        shortcut = PanelShortcutController(settings: settings, registrar: ClarityRegistrar(), action: {})
        notificationAccess = NotificationAccess(client: notificationClient, observesActivation: false)
    }

    func setPermission(_ permission: NotificationPermission) async {
        notificationClient.permission = permission
        await notificationAccess.refreshNow()
    }

    func read() async {
        codex.start(scheduleTimer: false); claude.start(scheduleTimer: false)
        for _ in 0..<100 where UsageRefresh.isRefreshing(codex: codex, claude: claude) { await Task.yield() }
    }

    func stop() { shortcut.stop(); threads.stop(); codex.stop(); claude.stop() }
}

@MainActor
func clarityPNG<V: View>(_ view: V, _ name: String, scale: Double = 1) throws -> CGSize {
    let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/settings-clarity")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let renderer = ImageRenderer(content: view.background(Color(nsColor: .windowBackgroundColor)))
    renderer.scale = scale
    let image = try #require(renderer.nsImage)
    let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
    try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(name + ".png"))
    return image.size
}

/// AppKit-backed List/Form cannot be captured by ImageRenderer; keep the host window hidden.
@MainActor
func clarityHostedPNG<V: View>(_ view: V, size: CGSize, name: String, appearance: NSAppearance.Name = .aqua) throws -> CGSize {
    let host = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    host.frame = NSRect(origin: .zero, size: size)
    window.appearance = NSAppearance(named: appearance)
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/settings-clarity")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(name + ".png"))
    #expect(!window.isVisible)
    window.contentView = nil
    return host.frame.size
}

@MainActor
@Suite("Settings view")
struct SettingsViewTests {
    @Test("Every settings pane renders at its fixed size")
    func panes() async throws {
        let f = ClarityFixture()
        defer { f.stop() }
        await f.read()
        for longName in [false, true] {
            if longName { f.settings.setNickname(String(repeating: "Long name ", count: 4), for: .codex) }
            for pane in SettingsPane.allCases {
                for dark in [false, true] {
                    let view = SettingsView(settings: f.settings, shortcut: f.shortcut, notificationAccess: f.notificationAccess,
                                            recordShortcut: {}, pane: pane)
                        .frame(width: pane.size.width, height: pane.size.height)
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let actual = try clarityHostedPNG(view, size: pane.size, name: "settings-\(pane)-\(dark)-\(longName)")
                    #expect(actual == pane.size)
                }
            }
        }
    }

    @Test("The remaining Menu Bar help describes the live readout")
    func menuBarHelp() {
        #expect(MenuBarReadingHelp.title == "Reading your menu bar")
        #expect(MenuBarReadingHelp.width == 380)
        #expect(!SettingsView.badgeFooter.contains("Settings › Accounts"))
        let f = ClarityFixture()
        defer { f.stop() }
        let input = MenuBarInputAdapter.input(threads: f.threads, codex: f.codex, claude: f.claude,
                                              settings: f.settings, now: f.clock.wall())
        let reading = MenuBarReadingHelp(presentation: MenuBarReadoutFormatter.resolve(input))
        for dark in [false, true] {
            let renderer = ImageRenderer(content: reading.environment(\.colorScheme, dark ? .dark : .light))
            #expect(renderer.nsImage.map { $0.size.width == 380 && $0.size.height > 100 && $0.size.height < 480 } == true)
        }
    }

    @Test("Menu Bar labels: Also show others and Badge position keep their stored values")
    func renamedLabels() {
        #expect(MenuBarHighestAlso.allCases.map(\.label) == ["No", "At 75% or more", "At 90% or more"])
        #expect(MenuBarHighestAlso.allCases.map(\.rawValue) == ["nothingElse", "atLeast75", "atLeast90"])
        #expect(MenuBarCodexMarker.allCases.map(\.rawValue) == ["subscript", "badge"])
    }
}


extension SettingsViewTests {
    @Test("Notifications pane renders at its fixed size in every permission state; tab order ends with it")
    func notificationsPane() async throws {
        #expect(SettingsPane.allCases.last == .notifications)
        #expect(SettingsPane.allCases.map(\.rawValue) == ["General", "Menu Bar", "Keep Awake", "Accounts", "Notifications"])
        let f = ClarityFixture()
        defer { f.stop() }
        let pane = SettingsPane.notifications
        for permission in [NotificationPermission.notAllowedYet, .allowed, .offInSystemSettings, .unavailable] {
            await f.setPermission(permission)
            #expect(f.notificationAccess.permission == permission)
            // Event choices remain editable before system permission is granted.
            // The "macOS asks once" hint shows only before macOS has asked.
            #expect(NotificationSettings.footer(permission).contains("Allow…") == (permission == .notAllowedYet))
            for flag in [\SettingsStore.notifyNeedsYou, \.notifyUsageHigh, \.notifyUsageReset, \.notifyHoldEnding,
                         \.notifyHoldEndedAwake, \.notifyResetExpiry, \.notifyProviderIncident] {
                let before = f.settings[keyPath: flag]
                f.settings[keyPath: flag] = !before
                #expect(f.settings[keyPath: flag] == !before)
                f.settings[keyPath: flag] = before
            }
            for threshold in NotificationPrefs.availableThresholds {
                f.settings.notifyUsageThreshold = threshold
                #expect(f.settings.notifyUsageThreshold == threshold)
            }
            for enabled in [false, true] {
                f.settings.notificationsEnabled = enabled
                for dark in [false, true] {
                    let view = SettingsView(settings: f.settings, shortcut: f.shortcut, notificationAccess: f.notificationAccess,
                                            recordShortcut: {}, pane: pane)
                        .frame(width: pane.size.width, height: pane.size.height)
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let actual = try clarityHostedPNG(view, size: pane.size, name: "settings-notifications-\(permission)-\(enabled)-\(dark)")
                    #expect(actual == pane.size)
                }
            }
        }
        // Rendering and refreshing never ask for permission.
        #expect(f.notificationClient.authorizationRequests == 0)
        // Allow… is the one request, and the pane follows the answer.
        await f.setPermission(.notAllowedYet)
        f.notificationClient.permission = .allowed
        await f.notificationAccess.allow().value
        #expect(f.notificationClient.authorizationRequests == 1)
        #expect(f.notificationAccess.permission == .allowed)
    }
}

extension ClaudeModelRowTests {
    @MainActor
    @Test("Highest used note survives hidden model rows and shares the bar winner; refresh endpoints are inert")
    func highestUsedFixtures() async throws {
        let f = ClarityFixture()
        defer { f.stop() }
        await f.read()
        #expect(UsageRefresh.disabledReason(codex: f.codex, claude: f.claude) == "Ready in 15s")
        for setting in ClaudeModelLimitsSetting.allCases {
            let block = ClaudeAccountBlock(store: f.claude, modelLimits: setting, name: "Claude", now: f.clock.wall(), showsHighestUsed: true)
            #expect(block.highestUsedNote?.text == "Highest used: Spark weekly · 72%")
            #expect(ClaudeAccountBlock(store: f.claude, modelLimits: setting, name: "Claude", now: f.clock.wall()).highestUsedNote == nil)
            for dark in [false, true] {
                _ = try clarityPNG(block.frame(width: 348).padding(16).background(dark ? Color(white: 0.12) : Color.white).environment(\.colorScheme, dark ? .dark : .light),
                                   "winner-\(setting)-\(dark)", scale: 2)
            }
        }
        for ready in [false, true] {
            if ready { f.clock.advance(15) }
            #expect((UsageRefresh.disabledReason(codex: f.codex, claude: f.claude) == nil) == ready)
            for reduceMotion in [false, true] {
                for dark in [false, true] {
                    let section = UsageSection(codex: f.codex, claude: f.claude, claude2: f.settings.claude2Store, modelLimits: .hidden, showsHighestUsed: true)
                        .content(reduceMotion: reduceMotion)
                        .frame(width: 348).padding(16)
                        .background(dark ? Color(white: 0.12) : Color.white)
                        .environment(\.colorScheme, dark ? .dark : .light)
                    _ = try clarityPNG(section, "refresh-\(ready)-\(reduceMotion)-\(dark)", scale: 2)
                }
            }
        }
        f.clock.advance(700)
        let stale = ClaudeAccountBlock(store: f.claude, modelLimits: .hidden, name: "Claude", now: f.clock.wall(), showsHighestUsed: true)
        #expect(stale.highestUsedNote?.text.contains("last known 72%") == true)
        _ = try clarityPNG(stale.frame(width: 348).padding(16), "winner-stale", scale: 2)
        for percent in [nil, 10.0] as [Double?] {
            let other = ClarityFixture(modelPercent: percent)
            defer { other.stop() }
            await other.read()
            #expect(ClaudeAccountBlock(store: other.claude, modelLimits: .hidden, name: "Claude", now: other.clock.wall(), showsHighestUsed: true).highestUsedNote == nil)
        }
    }
}

extension MenuBarLayoutTests {
    @MainActor
    @Test("Mode, fallback and waiting fixtures with both labels and markers at 1x and 2x")
    func modeFixtures() throws {
        for labels in MenuBarLabelStyle.allCases {
            for marker in MenuBarCodexMarker.allCases {
                for dark in [false, true] {
                    for scale in [1.0, 2.0] {
                        let rows = VStack(alignment: .leading, spacing: 12) {
                            ForEach(MenuBarMode.allCases, id: \.self) { mode in
                                ForEach([AggregateState.idle, .working, .waiting, .unknown], id: \.self) { state in
                                    ForEach([false, true], id: \.self) { empty in
                                        let input = MenuBarInput(aggregate: state, counts: AttentionCounts(working: 1, waiting: 100, unknown: 0),
                                            codex: MenuBarFixtures.codex, codex2: MenuBarFixtures.codex2, claude: MenuBarFixtures.claude,
                                            preferences: MenuBarPreferences(mode: mode, limits: empty ? [:] : MenuBarLimit.allHighest, labels: labels, codexMarker: marker),
                                            now: MenuBarFixtures.now)
                                        let p = MenuBarReadoutFormatter.resolve(input)
                                        HStack {
                                            Text("\(mode.label) · \(String(describing: state))\(empty ? " · empty" : "")")
                                                .font(.caption).frame(width: 180, alignment: .leading)
                                            Image(nsImage: MenuBarImageRenderer.image(for: p, height: 24)).renderingMode(.template)
                                                .foregroundStyle(dark ? Color.white : Color.black)
                                        }
                                    }
                                }
                            }
                        }.padding(16).background(dark ? Color(white: 0.12) : Color.white)
                            .environment(\.colorScheme, dark ? .dark : .light)
                        _ = try clarityPNG(rows, "modes-\(labels)-\(marker)-\(dark)-\(scale)", scale: scale)
                    }
                }
            }
        }
    }
}

private actor ClarityResponses {
    var results: [Result<ClaudeUsageReading, ClaudeUsageError>]
    init(_ results: [Result<ClaudeUsageReading, ClaudeUsageError>]) { self.results = results }
    func next() throws -> ClaudeUsageReading { try results.removeFirst().get() }
}

extension ClaudeModelRowTests {
    @MainActor
    @Test("Winner caption retains stale, failed, previous-account and paused metadata")
    func retainedWinner() async throws {
        let clock = ClarityClock()
        let at = clock.wall()
        func reading(_ date: Date, email: String, models: [ClaudeModelWindow]?) -> ClaudeUsageReading {
            ClaudeUsageReading(fiveHour: .value(UsageWindow(durationMinutes: 300, usedPercent: 0, resetsAt: nil, observedAt: date)),
                weekly: .notReported, modelScoped: models, legacyModels: [:], account: ClaudeAccountInfo(email: email),
                subscriptionType: nil, receivedAt: date, claudeVersion: nil)
        }
        let model = ClaudeModelWindow(id: "spark", displayName: "Spark\n", window: UsageWindow(durationMinutes: 10080,
            usedPercent: 72, resetsAt: nil, observedAt: at))
        let responses = ClarityResponses([
            .success(reading(at, email: "a@example.test", models: [model])),
            .success(reading(at.addingTimeInterval(15), email: "a@example.test", models: nil)),
            .failure(.timedOut),
            .success(reading(at.addingTimeInterval(45), email: "b@example.test", models: [model])),
            .failure(.unexpectedActivity),
        ])
        let store = ClaudeUsageStore(clock: clock.now, wallClock: clock.wall, probe: { try await responses.next() },
                                    setupCheck: { .init(configExists: true, executableExists: true) })
        defer { store.stop() }
        store.start(scheduleTimer: false)
        for state in 0..<5 {
            if state > 0 { clock.advance(15); #expect(store.refresh()) }
            for _ in 0..<100 where store.row.isRefreshing { await Task.yield() }
            let block = ClaudeAccountBlock(store: store, modelLimits: .hidden, name: "Claude", now: clock.wall(), showsHighestUsed: true)
            let note = try #require(block.highestUsedNote)
            #expect(note.text.contains(state == 0 ? "· 72%" : "last known 72%"))
            if state == 1 { #expect(note.help.contains("Retained from an earlier reading")) }
            if state == 2 { #expect(note.help.contains(ClaudeUsageError.timedOut.displayMessage)) }
            if state == 3 { #expect(note.help.contains("Previous account’s data")) }
            if state == 4 { #expect(note.help.contains("Paused after unexpected activity")) }
            _ = try clarityPNG(block.frame(width: 348).padding(16).background(Color.white), "winner-metadata-\(state)", scale: 2)
        }
    }
}

extension SettingsViewTests {
    @Test("Accounts and Menu Bar panes render at their fixed size with Claude 2 on")
    func claude2Panes() async throws {
        let f = ClarityFixture()
        defer { f.stop() }
        await f.read()
        f.settings.claude2Enabled = true
        f.settings.setNickname("Home", for: .claude2)
        for pane in [SettingsPane.accounts, .menuBar] {
            let view = SettingsView(settings: f.settings, shortcut: f.shortcut, notificationAccess: f.notificationAccess,
                                    recordShortcut: {}, pane: pane)
                .frame(width: pane.size.width, height: pane.size.height)
            let actual = try clarityHostedPNG(view, size: pane.size, name: "settings-\(pane)-claude2")
            #expect(actual == pane.size)
        }
        f.settings.claude2Enabled = false
    }

    @Test("Claude 2 status: rule problems, missing folder, same login, login hint, OK with age")
    func claude2Status() {
        func reading(_ email: String?) -> ClaudeUsageReading {
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            return ClaudeUsageReading(
                fiveHour: .value(UsageWindow(durationMinutes: 300, usedPercent: 5, resetsAt: nil, observedAt: at)),
                weekly: .notReported, modelScoped: [], legacyModels: [:], account: ClaudeAccountInfo(email: email),
                subscriptionType: "max", receivedAt: at, claudeVersion: nil)
        }
        var ok = ClaudeUsageRow(); ok.apply(reading("b@example.test"))
        var same = ClaudeUsageRow(); same.apply(reading("B@example.test"))
        var other = ClaudeUsageRow(); other.apply(reading("a@example.test"))
        var anonymous = ClaudeUsageRow(); anonymous.apply(reading(nil))
        #expect(ClaudeUsageRow.isSameLogin(ok, same) == (ClaudeUsageRow.identity(email: "b@example.test", organization: nil)
            == ClaudeUsageRow.identity(email: "B@example.test", organization: nil)))
        #expect(ClaudeUsageRow.isSameLogin(ok, ok) && !ClaudeUsageRow.isSameLogin(ok, other))
        #expect(!ClaudeUsageRow.isSameLogin(anonymous, anonymous) && !ClaudeUsageRow.isSameLogin(ClaudeUsageRow(), ok))

        var login = ClaudeUsageRow(); login.apply(error: .loginRequired)
        func status(problem: Claude2Folder.Problem? = nil, exists: Bool = true, row: ClaudeUsageRow = ClaudeUsageRow(),
                    sameLogin: Bool = false, age: TimeInterval? = nil) -> String? {
            Claude2Status.resolve(problem: problem, folderExists: exists, row: row, isPaused: false,
                                  sameLogin: sameLogin, folderText: "~/.claude-alt", age: age)?.text
        }
        #expect(status(problem: .firstAccountFolder) == "That is the first Claude account’s folder")
        #expect(status(exists: false, row: ok) == "Folder not found")
        #expect(status(row: ok, sameLogin: true) == "Same login as Claude — check the folder")
        #expect(status(row: login) == "Login required — run CLAUDE_CONFIG_DIR=~/.claude-alt claude and /login")
        #expect(status(row: ok, age: 120) == "OK · updated 2m ago")
        #expect(status() == nil)
        // The status never shows an email.
        for text in [status(row: ok), status(row: ok, sameLogin: true)].compactMap({ $0 }) { #expect(!text.contains("@")) }
    }
}

extension SettingsViewTests {
    @Test("Marker toggles and positions render in the settings pane and real readout at both scales and appearances")
    func limitMarkerFixtures() async throws {
        let f = ClarityFixture()
        defer { f.stop() }
        await f.read()
        f.settings.menuBarLimits = MenuBarLimit.migrate(["codexFiveHour", "claudeWeekly"])
        for dark in [false, true] {
            for scale in [1.0, 2.0] {
                for (index, position) in MenuBarMarkerPosition.allCases.enumerated() {
                    f.settings.menuBarFiveHourMarker = true
                    f.settings.menuBarWeeklyMarker = true
                    f.settings.menuBarMarkerPosition = position
                    let p = MenuBarReadoutFormatter.resolve(MenuBarInputAdapter.input(
                        threads: f.threads, codex: f.codex, claude: f.claude, settings: f.settings, now: f.clock.wall()))
                    #expect(p.fiveHourMarker && p.weeklyMarker && p.markerPosition == position)
                    _ = try clarityPNG(Image(nsImage: MenuBarImageRenderer.image(for: p, height: 24))
                        .renderingMode(.template).foregroundStyle(dark ? Color.white : Color.black)
                        .padding(12).background(dark ? Color.black : Color.white),
                        "limit-markers-\(index)-\(dark)-\(scale)", scale: scale)
                }
            }
            let pane = SettingsPane.menuBar
            let view = SettingsView(settings: f.settings, shortcut: f.shortcut, notificationAccess: f.notificationAccess,
                recordShortcut: {}, pane: pane).frame(width: pane.size.width, height: pane.size.height)
                .environment(\.colorScheme, dark ? .dark : .light)
            #expect(try clarityHostedPNG(view, size: pane.size, name: "marker-settings-\(dark)") == pane.size)
        }
    }
}


extension SettingsViewTests {
    @Test("Antigravity Add offers only Highest until buckets are read, then the visible windowed buckets")
    func antigravityAdditions() {
        let f = ClarityFixture()
        let store = AntigravityUsageStore(clock: { .now }, probe: { .init(buckets: [], receivedAt: Date()) })
        let settings = SettingsStore(storage: ClarityStorage.upgraded(), threadStore: f.threads, codexStore: f.codex,
                                     claudeStore: f.claude, antigravityStore: store)
        defer { store.stop(); f.stop() }
        let list = MenuBarLimitList(settings: settings, claude: f.claude, claude2: settings.claude2Store, antigravity: store)
        #expect(list.additions(for: .antigravity) == [MenuBarLimit(.antigravity, .highest)])
        let at = Date()
        func bucket(_ id: String, _ raw: String, _ group: String) -> AntigravityBucket {
            .init(id: id, name: "Synthetic", group: group, description: "Fixture", rawWindow: raw, usedPercent: 25,
                  resetsAt: at.addingTimeInterval(3600), observedAt: at)
        }
        store.seedForPreview(.init(buckets: [bucket("gemini-5h", "5h", "Gemini"), bucket("gemini-weekly", "weekly", "Gemini"),
                                             bucket("gemini-argon-wtu-weekly", "weekly", "Argon"), bucket("3p-5h", "5h", "Claude and GPT"),
                                             bucket("future", "later", "Gemini")], receivedAt: at))
        #expect(Set(list.additions(for: .antigravity)) == Set([MenuBarLimit(.antigravity, .highest)] + ["gemini-5h", "gemini-weekly", "gemini-argon-wtu-weekly"]
            .map { MenuBarLimit(.antigravity, .window(.bucket($0))) }), "shared is hidden by default; an unknown window is unavailable")
    }

    @Test("Model reports disappearing and returning never remove a saved list row or rule")
    func limitListModelReports() async {
        let f = ClarityFixture()
        defer { f.stop() }
        let model = MenuBarLimit(.claude, .window(.model("spark")))
        f.settings.toggle(model)
        f.settings.setRule(.atLeast75, for: model)
        let saved = MenuBarLimit.storageValue(f.settings.menuBarLimits)
        let list = MenuBarLimitList(settings: f.settings, claude: f.claude, claude2: f.settings.claude2Store, antigravity: f.settings.antigravityStore)
        #expect(list.detail(for: model) == "Not reported now")
        await f.read()
        #expect(list.detail(for: model) == nil)
        #expect(!list.additions(for: .claude).contains(model))
        f.claude.reset()
        #expect(list.detail(for: model) == "Not reported now" && list.rows.contains(model))
        #expect(f.claude.refresh())
        for _ in 0..<100 where f.claude.row.isRefreshing { await Task.yield() }
        #expect(list.detail(for: model) == nil)
        #expect(MenuBarLimit.storageValue(f.settings.menuBarLimits) == saved)
    }
}

extension SettingsViewTests {
    @Test("Account toggle subtitle preserves status and unread/off fallbacks")
    func accountToggleSubtitle() {
        #expect(AccountStatusRow.text(status: nil, enabled: true) == "Not read yet")
        #expect(AccountStatusRow.text(status: nil, enabled: false) == "Off")
        for status in [("OK · updated 12s ago", false), ("Login required — run codex login", true)] {
            #expect(AccountStatusRow.text(status: status, enabled: true) == status.0)
        }
    }
}

extension SettingsViewTests {
    @Test("Limit default rule copy follows the live Show usage setting")
    func defaultRuleCopy() {
        for rule in MenuBarShowUsage.allCases {
            #expect(MenuBarLimitList.defaultRuleLabel(rule) == "Default (\(rule.label))")
        }
        #expect(MenuBarLimitList.defaultRuleLabel(.always) == "Default (Always)")
        #expect(MenuBarLimitList.ruleFooter == "Each limit uses the Show usage setting above unless you pick its own rule here.")
    }
}

@MainActor
@Suite("Quota row alignment")
struct QuotaRowAlignmentTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func row(_ title: String, stale: Bool = false) -> UsageWindowRow {
        UsageWindowRow(account: "antigravity", item: UsageWindowItem(id: "test", label: title,
            window: UsageWindow(durationMinutes: 10_080, usedPercent: 100, resetsAt: now.addingTimeInterval(500_000), observedAt: now), retainedAge: stale ? 3_600 : nil),
            now: now, provider: "antigravity", slot: "antigravity")
    }
    @Test func fitBoundaryAndRightEdge() throws {
        func render(_ title: String, width: CGFloat) throws -> NSBitmapImageRep {
            let renderer = ImageRenderer(content: row(title).frame(width: width).environment(\.colorScheme, .light).background(Color.white))
            let image = try #require(renderer.nsImage)
            return try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        }
        let short = try render("Gemini · weekly", width: 348)
        let long = try render("An exceptionally long Antigravity family with a weekly quota", width: 348)
        #expect(short.pixelsHigh == long.pixelsHigh)
        #expect(short.pixelsWide == 348 && long.pixelsWide == 348)
        // The percentage and right edge of the bar stay at exactly the same pixels.
        for y in 0..<short.pixelsHigh {
            for x in (short.pixelsWide - 40)..<short.pixelsWide {
                #expect(short.colorAt(x: x, y: y) == long.colorAt(x: x, y: y))
            }
        }
        let narrow = try render("An exceptionally long Antigravity family", width: 90)
        #expect(narrow.pixelsHigh > short.pixelsHigh)
        for size in [DynamicTypeSize.large, .xLarge, .accessibility1] {
            for width in [CGFloat(348), 180] {
                let content = VStack {
                    row("A long Antigravity family · weekly")
                    row("A retained family · weekly", stale: true)
                    Text("Other limit · Window unknown: Unavailable").font(.caption)
                    Text("Probe timed out").font(.caption)
                }.frame(width: width).environment(\.dynamicTypeSize, size)
                _ = try clarityHostedPNG(content, size: CGSize(width: width, height: 240), name: "quota-polish-\(size)-\(width)")
            }
        }
    }
}

extension SettingsViewTests {
    @Test("Devin Add offers only Weekly")
    func devinAdditions() {
        let f = ClarityFixture()
        defer { f.stop() }
        let list = MenuBarLimitList(settings: f.settings, claude: f.claude, claude2: f.settings.claude2Store, antigravity: f.settings.antigravityStore)
        let weekly = MenuBarLimit(.devin, .window(.weekly))
        #expect(list.additions(for: .devin) == [weekly])
        f.settings.toggle(weekly)
        #expect(list.additions(for: .devin).isEmpty)
    }
}
