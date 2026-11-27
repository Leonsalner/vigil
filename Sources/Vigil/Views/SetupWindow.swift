import AppKit
import SwiftUI
import VigilCLICore

/// What the setup assistant reads besides settings; injected in tests.
@MainActor
struct SetupEnvironment {
    /// T3's settings file, read only for instance homePaths (folder suggestions).
    var t3SettingsURL: URL = T3Instances.defaultSettingsURL
    /// The account the closed-lid rule names.
    var user: String = NSUserName()
    /// Whether `agy` is installed; injected in tests so Accounts never probes live PATH.
    var antigravityDetected: () -> Bool = { (try? AntigravityUsageProbe.resolve(.init())) != nil }
    /// Bundled CLI helper lookup; injected in tests so Command-line and Done stay deterministic.
    var helperURL: () -> URL? = { CommandLineToolSettings.helperURL }
}

/// SU1: the setup assistant's pages and their order. Every control writes straight through
/// `SettingsStore`, so leaving early keeps whatever was already chosen.
@MainActor
final class SetupFlow: ObservableObject {
    enum Page: Int, CaseIterable {
        case welcome, accounts, commandLine, closedLid, notifications, done
    }

    @Published private(set) var page: Page = .welcome
    let settings: SettingsStore
    /// Closes the window; set by the window controller.
    var close: () -> Void = {}

    init(settings: SettingsStore) {
        self.settings = settings
    }

    /// Run Setup… opens on Welcome with the current values; nothing is reset.
    func restart() { page = .welcome }
    func next() { if let next = Page(rawValue: page.rawValue + 1) { page = next } }
    func back() { if let previous = Page(rawValue: page.rawValue - 1) { page = previous } }

    /// The all-accounts-off note sits under the last Accounts section (Devin).
    static func accountsFooter(for account: AccountRef, allAccountsOff: Bool) -> String? {
        allAccountsOff && account == AccountRef.allCases.last ? "Usage stays hidden; agent tracking and keep-awake still work." : nil
    }

    /// Skip setup, Done and closing the window all count as done; no reminders follow.
    func skip() { settings.markSetupDone(); close() }
    func finish() { settings.markSetupDone(); close() }
    func windowClosed() { settings.markSetupDone() }
}

/// The Done page's checklist: ✓ or skipped for each part of setup.
@MainActor
enum SetupChecklist {
    struct Item: Equatable {
        let title: String
        let done: Bool
    }

    static func items(settings: SettingsStore, permission: NotificationPermission, helper: URL?,
                      fileManager: FileManager = .default) -> [Item] {
        let link = CLIPathLink.defaultLinkURL(userHome: settings.userHome).path
        let linked = helper.map { (try? fileManager.destinationOfSymbolicLink(atPath: link)) == $0.path } ?? false
        let lidReady = settings.closedLidProtection && [.inactive, .active].contains(settings.closedLid.state)
        return [
            Item(title: "Accounts", done: !settings.allAccountsOff),
            Item(title: "Command-line tool", done: linked),
            Item(title: "Closed lid", done: lidReady),
            Item(title: "Notifications", done: settings.notificationsEnabled && permission == .allowed),
        ]
    }

    /// The keep-awake defaults, which live in Settings › Keep Awake rather than on a page.
    static func keepAwakeLine(_ settings: SettingsStore) -> String {
        "Stays awake \(MenuLabels.minutes(settings.afterAgentsStop)) after agents stop · pauses below \(settings.batteryThreshold)% battery"
    }
}

struct SetupView: View {
    @ObservedObject var flow: SetupFlow
    @ObservedObject var settings: SettingsStore
    @ObservedObject var notificationAccess: NotificationAccess
    let environment: SetupEnvironment
    let openSettings: () -> Void
    private let externalMotion: SetupMotionController?
    @State private var fallbackMotion = SetupMotionController()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        flow: SetupFlow,
        settings: SettingsStore,
        notificationAccess: NotificationAccess,
        environment: SetupEnvironment,
        openSettings: @escaping () -> Void,
        motion: SetupMotionController? = nil
    ) {
        self.flow = flow
        self.settings = settings
        self.notificationAccess = notificationAccess
        self.environment = environment
        self.openSettings = openSettings
        self.externalMotion = motion
    }

    private var motion: SetupMotionController { externalMotion ?? fallbackMotion }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if flow.page == .welcome {
                    welcomePage
                        .transition(SetupFormTransition())
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        SetupWorkingHeader(
                            page: flow.page,
                            insertionOffset: reduceMotion ? 0 : motion.headerInsertionOffsetX
                        )

                        ZStack {
                            workingForm
                                .id(flow.page)
                                .transition(SetupFormTransition())
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .transition(SetupFormTransition())
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                SetupForgeOrnament(page: flow.page, motion: motion, reduceMotion: reduceMotion)
                    .id(motion.presentationID)
            }
            .transaction { transaction in
                if reduceMotion { transaction.animation = nil }
            }

            Divider()
            HStack {
                if flow.page != .done {
                    Button("Skip setup") { flow.skip() }
                }
                Spacer()
                if flow.page != .welcome {
                    Button("Back") { move(to: previousPage, flow.back) }
                }
                Button(primaryTitle) { primary() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: SetupWindowController.size.width, height: SetupWindowController.size.height)
        .onChange(of: reduceMotion, initial: true) { _, enabled in
            motion.setReduceMotion(enabled)
        }
        .onChange(of: flow.page) { old, new in
            motion.didNavigate(from: old, to: new)
        }
    }

    private var primaryTitle: String {
        switch flow.page {
        case .welcome: "Set Up"
        case .done: "Done"
        default: "Continue"
        }
    }

    private var nextPage: SetupFlow.Page? { SetupFlow.Page(rawValue: flow.page.rawValue + 1) }
    private var previousPage: SetupFlow.Page? { SetupFlow.Page(rawValue: flow.page.rawValue - 1) }

    private func primary() {
        if flow.page == .done { flow.finish() } else { move(to: nextPage, flow.next) }
    }

    /// In-place form crossfade with directional header and ornament cues; immediate with Reduce Motion.
    private func move(to target: SetupFlow.Page?, _ change: () -> Void) {
        if let target {
            motion.willNavigate(from: flow.page, to: target)
        }
        withAnimation(reduceMotion ? nil : SetupMotionPolicy.pageTransitionAnimation, change)
    }

    private var welcomePage: some View {
        VStack(spacing: 10) {
            Text("Welcome to Vigil").font(.title2.bold())
            Text("Vigil keeps your Mac awake while agents work and shows your usage limits.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340)
        }
        .padding(.top, SetupOrnamentLayout.welcomeCopyTopPadding)
        .padding(.horizontal, 32)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var workingForm: some View {
        switch flow.page {
        case .welcome:
            EmptyView()
        case .accounts:
            Form {
                SetupAccounts(settings: settings, codex: settings.codexStore, claude: settings.claudeStore,
                              claude2: settings.claude2Store, environment: environment)
            }
            .formStyle(.grouped)
            .padding(.bottom, 8)
        case .commandLine:
            Form {
                Section { CommandLineToolSettings(helper: environment.helperURL()) }
            }
            .formStyle(.grouped)
            .padding(.bottom, 8)
        case .closedLid:
            Form {
                Section {
                    Toggle("Keep awake with the lid closed", isOn: $settings.closedLidProtection)
                    ClosedLidSetupRow(settings: settings, controller: settings.closedLid, user: environment.user)
                }
                .onAppear { settings.closedLid.resetRetryBackoff() }
            }
            .formStyle(.grouped)
            .padding(.bottom, 8)
        case .notifications:
            Form {
                SetupNotificationRow(settings: settings, access: notificationAccess)
            }
            .formStyle(.grouped)
            .padding(.bottom, 8)
            .animation(reduceMotion ? nil : SetupMotionPolicy.pageTransitionAnimation,
                       value: SetupNotificationRow.showsTypes(enabled: settings.notificationsEnabled, permission: notificationAccess.permission))
        case .done:
            Form {
                Section {
                    ForEach(SetupChecklist.items(settings: settings, permission: notificationAccess.permission,
                                                 helper: environment.helperURL()), id: \.title) { item in
                        LabeledContent(item.title) {
                            if item.done {
                                Label("Done", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                            } else {
                                Text("Skipped").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section { LaunchAtLoginRow() }
                Section {
                    HStack {
                        Text(SetupChecklist.keepAwakeLine(settings)).font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Settings") { openSettings() }
                    }
                }
            }
            .formStyle(.grouped)
            .padding(.bottom, 8)
        }
    }
}

/// Reserve the tallest header using text only, so native form controls never move between pages.
struct SetupWorkingHeader: View {
    let page: SetupFlow.Page
    let insertionOffset: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(SetupFlow.Page.allCases.filter { $0 != .welcome }, id: \.self) { page in
                header(for: page)
                    .hidden()
                    .accessibilityHidden(true)
            }

            header(for: page)
                .id(page)
                .transition(SetupHeaderTransition(offsetX: insertionOffset))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func header(for page: SetupFlow.Page) -> some View {
        let text = copy(for: page)
        return SetupPageHeader(
            title: text.title,
            subtitle: text.subtitle,
            trailingClearance: SetupOrnamentLayout.headerTrailingClearance(for: page)
        )
    }

    private func copy(for page: SetupFlow.Page) -> (title: String, subtitle: String) {
        switch page {
        case .welcome:
            ("", "")
        case .accounts:
            ("Accounts", "Turn on the accounts whose usage limits you want to see.")
        case .commandLine:
            ("Command-line tool", "Lets agents read your limits and keep the Mac awake from Terminal.")
        case .closedLid:
            ("Closed lid", "Lets agents keep working with the lid closed. When Vigil lets go, it puts the Mac to sleep.")
        case .notifications:
            ("Notifications", "Banners when an agent needs you or a limit runs high.")
        case .done:
            ("All set", "You can change any of this in Settings.")
        }
    }
}

/// A page title and subtitle, leaving trailing clearance for the persistent header ornament.
private struct SetupPageHeader: View {
    let title: String
    let subtitle: String
    let trailingClearance: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.bold())
            Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 20)
        .padding(.trailing, trailingClearance)
        .padding(.top, 20)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Accounts page: Codex and Claude take two each; Antigravity and Devin one. Detected accounts show
/// "Found" but start off, because turning one on starts its probe.
private struct SetupAccounts: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var codex: CodexUsageStore
    @ObservedObject var claude: ClaudeUsageStore
    @ObservedObject var claude2: ClaudeUsageStore
    let environment: SetupEnvironment
    @State private var codexSuggestions: [String] = []
    @State private var claudeSuggestions: [String] = []
    @State private var codexProblem: AccountFolder.Problem?
    @State private var claudeProblem: AccountFolder.Problem?
    @State private var antigravityDetected: Bool?
    @State private var devinDetected: Bool?

    var body: some View {
        Section("Codex") {
            primary(.codex, folder: "~/.codex", isOn: $settings.codexEnabled, lock: codex.accountSwitchLock(.codex))
            if settings.codexEnabled {
                AccountStatusRow(status: PrimaryAccountStatus.codex(codex), enabled: true)
            }
            Toggle(AccountRef.codex2.headingTitle, isOn: $settings.codex2Enabled)
                .disabled(codex.accountSwitchLock(.codex2) != nil || settings.codex2Folder == nil && !settings.codex2Enabled)
                .accessibilityLabel("Codex account 2 enabled")
            if settings.codex2Enabled || settings.codex2Folder == nil {
                SecondAccountFolderField(settings: settings, account: .codex2, problem: $codexProblem, suggestions: codexSuggestions)
            }
            if settings.codex2Enabled || codexProblem != nil {
                AccountStatusRow(status: SecondCodexAccountSection.status(
                    enabled: settings.codex2Enabled, problem: codexProblem,
                    folderExists: settings.codex2FolderURL.map(UsageSetupCheck.directoryExists) ?? false,
                    row: codex.row(for: .codex2), folderText: settings.codex2Folder, age: codex.age(.codex2)
                ), enabled: settings.codex2Enabled)
            }
        }
        Section {
            primary(.claude, folder: "~/.claude", isOn: $settings.claudeEnabled, lock: nil)
            if settings.claudeEnabled {
                AccountStatusRow(status: PrimaryAccountStatus.claude(claude), enabled: true)
            }
            Toggle(AccountRef.claude2.headingTitle, isOn: $settings.claude2Enabled)
                .disabled(settings.claude2Folder == nil && !settings.claude2Enabled)
                .accessibilityLabel("Claude account 2 enabled")
            if settings.claude2Enabled || settings.claude2Folder == nil {
                SecondAccountFolderField(settings: settings, account: .claude2, problem: $claudeProblem, suggestions: claudeSuggestions)
            }
            if settings.claude2Enabled || claudeProblem != nil {
                AccountStatusRow(status: SecondClaudeAccountSection.status(
                    enabled: settings.claude2Enabled, problem: claudeProblem,
                    folderExists: settings.claude2FolderURL.map(UsageSetupCheck.directoryExists) ?? false,
                    row: claude2.row, isPaused: claude2.isPausedAfterActivity,
                    sameLogin: ClaudeUsageRow.isSameLogin(claude.row, claude2.row),
                    folderText: settings.claude2Folder, age: claude2.age
                ), enabled: settings.claude2Enabled)
            }
        } header: {
            Text("Claude")
        }
        AntigravityAccountSection(settings: settings, store: settings.antigravityStore, place: .setup, detected: antigravityDetected,
                                  footer: SetupFlow.accountsFooter(for: .antigravity, allAccountsOff: settings.allAccountsOff))
        DevinAccountSection(settings: settings, store: settings.devinStore, place: .setup, detected: devinDetected,
                            footer: SetupFlow.accountsFooter(for: .devin, allAccountsOff: settings.allAccountsOff))
        .onAppear {
            antigravityDetected = environment.antigravityDetected()
            devinDetected = SetupFolderSuggestions.devinFound(userHome: settings.userHome)
            codexSuggestions = SetupFolderSuggestions.suggestions(.codex, userHome: settings.userHome, t3SettingsURL: environment.t3SettingsURL)
            claudeSuggestions = SetupFolderSuggestions.suggestions(.claude, userHome: settings.userHome, t3SettingsURL: environment.t3SettingsURL)
        }
    }

    private func primary(_ provider: AccountFolder.Provider, folder: String, isOn: Binding<Bool>, lock: String?) -> some View {
        let title = provider == .codex ? AccountRef.codex.headingTitle : AccountRef.claude.headingTitle
        let found = SetupFolderSuggestions.primaryFound(provider, userHome: settings.userHome)
        return Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(title) · \(folder)")
                Text(found ? "Found" : "Not found").font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(lock != nil)
        .accessibilityLabel("\(title) enabled")
    }
}

/// The setup switch shares Settings' master preference and asks macOS when enabled; once
/// notifications are allowed, the per-type switches follow in two untitled sections (agents,
/// then usage) so the page fits without scrolling, bound to the same settings.
struct SetupNotificationRow: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var access: NotificationAccess

    @discardableResult
    static func setEnabled(_ enabled: Bool, settings: SettingsStore, access: NotificationAccess) -> Task<Void, Never>? {
        settings.notificationsEnabled = enabled
        return enabled && access.permission == .notAllowedYet ? access.allow() : nil
    }

    static func showsTypes(enabled: Bool, permission: NotificationPermission) -> Bool {
        enabled && permission == .allowed
    }

    var body: some View {
        Section {
            Toggle("Allow notifications", isOn: Binding(
                get: { settings.notificationsEnabled },
                set: { Self.setEnabled($0, settings: settings, access: access) }
            ))
            .onAppear { access.refresh() }
            if settings.notificationsEnabled && access.permission != .allowed {
                LabeledContent("Notifications") {
                    HStack {
                        Text(SetupNotificationStatus.text(access.permission)).foregroundStyle(.secondary)
                        if access.permission == .offInSystemSettings {
                            Button("Open System Settings…") { NotificationSettings.openSystemSettings() }
                        }
                    }
                }
            }
        }
        if Self.showsTypes(enabled: settings.notificationsEnabled, permission: access.permission) {
            Section {
                Toggle(NotificationKind.needsYou.title, isOn: $settings[dynamicMember: NotificationKind.needsYou.setting])
            }
            Section {
                ForEach(NotificationKind.usage, id: \.self) { kind in
                    Toggle(kind.title, isOn: $settings[dynamicMember: kind.setting])
                }
            }
        }
    }
}

enum SetupNotificationStatus {
    static func text(_ permission: NotificationPermission) -> String {
        switch permission {
        case .notAllowedYet: "Not asked"
        case .allowed: "Allowed"
        case .offInSystemSettings: "Off in System Settings"
        case .unavailable: "Needs Vigil.app"
        }
    }
}

/// The setup assistant window: small, fixed, owned by the app like Settings. Vigil is an
/// accessory app, so it turns regular while the window is shown.
@MainActor
final class SetupWindowController: NSWindowController, NSWindowDelegate {
    static let size = CGSize(width: 480, height: 440)
    let flow: SetupFlow
    let motion: SetupMotionController
    private let setPolicy: (NSApplication.ActivationPolicy) -> Void
    private let presentWindow: (NSWindow) -> Void
    private let reduceMotionEnabled: () -> Bool

    init(settings: SettingsStore, notificationAccess: NotificationAccess, environment: SetupEnvironment = SetupEnvironment(),
         motion: SetupMotionController = SetupMotionController(),
         openSettings: @escaping () -> Void,
         setPolicy: @escaping (NSApplication.ActivationPolicy) -> Void = { _ = NSApp.setActivationPolicy($0) },
         presentWindow: @escaping (NSWindow) -> Void = { SettingsWindowController.present($0) },
         reduceMotionEnabled: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }) {
        flow = SetupFlow(settings: settings)
        self.motion = motion
        self.setPolicy = setPolicy
        self.presentWindow = presentWindow
        self.reduceMotionEnabled = reduceMotionEnabled
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "Set Up Vigil"
        let host = NSHostingController(rootView: SetupView(
            flow: flow, settings: settings, notificationAccess: notificationAccess,
            environment: environment, openSettings: openSettings, motion: motion
        ))
        host.sizingOptions = []
        host.view.frame.size = Self.size
        window.contentViewController = host
        window.setContentSize(Self.size)
        window.center()
        flow.close = { [weak self] in self?.window?.close() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show() {
        guard let window else { return }
        if !window.isVisible {
            motion.setReduceMotion(reduceMotionEnabled())
            flow.restart()
            motion.preparePresentation(page: flow.page)
        }
        setPolicy(.regular)
        presentWindow(window)
        if window.isKeyWindow {
            motion.windowKeyChanged(true)
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        motion.windowKeyChanged(true)
    }

    func windowDidResignKey(_ notification: Notification) {
        motion.windowKeyChanged(false)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        motion.windowOcclusionChanged(isVisible: window.occlusionState.contains(.visible))
    }

    func windowWillClose(_ notification: Notification) {
        window?.makeFirstResponder(nil)
        motion.windowClosed()
        flow.windowClosed()
        setPolicy(.accessory)
    }
}
