import AppKit
import SwiftUI
import VigilCLICore

/// What the setup assistant reads besides settings; injected in tests.
struct SetupEnvironment {
    /// T3's settings file, read only for instance homePaths (folder suggestions).
    var t3SettingsURL: URL = T3Instances.defaultSettingsURL
    /// The account the closed-lid rule names.
    var user: String = NSUserName()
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                page
                    .id(flow.page)
                    .transition(.opacity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if flow.page != .done {
                    Button("Skip setup") { flow.skip() }
                }
                Spacer()
                if flow.page != .welcome {
                    Button("Back") { move(flow.back) }
                }
                Button(primaryTitle) { primary() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: SetupWindowController.size.width, height: SetupWindowController.size.height)
    }

    private var primaryTitle: String {
        switch flow.page {
        case .welcome: "Set Up"
        case .done: "Done"
        default: "Continue"
        }
    }

    private func primary() {
        if flow.page == .done { flow.finish() } else { move(flow.next) }
    }

    /// A plain crossfade; immediate with Reduce Motion.
    private func move(_ change: () -> Void) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2), change)
    }

    @ViewBuilder private var page: some View {
        switch flow.page {
        case .welcome:
            VStack(spacing: 12) {
                Image(systemName: "sun.max")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Welcome to Vigil").font(.title2.bold())
                Text("Vigil keeps your Mac awake while agents work and shows your usage limits.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(32)
        case .accounts:
            SetupPage(title: "Accounts", subtitle: "Turn on the accounts whose usage limits you want to see.") {
                SetupAccounts(settings: settings, codex: settings.codexStore, claude: settings.claudeStore,
                              claude2: settings.claude2Store, environment: environment)
            }
        case .commandLine:
            SetupPage(title: "Command-line tool", subtitle: "Lets agents read your limits and keep the Mac awake from Terminal.") {
                Section { CommandLineToolSettings() }
            }
        case .closedLid:
            SetupPage(title: "Closed lid", subtitle: "Lets agents keep working with the lid closed. When Vigil lets go, it puts the Mac to sleep.") {
                Section {
                    Toggle("Keep awake with the lid closed", isOn: $settings.closedLidProtection)
                    ClosedLidSetupRow(settings: settings, controller: settings.closedLid, user: environment.user)
                }
                .onAppear { settings.closedLid.resetRetryBackoff() }
            }
        case .notifications:
            SetupPage(title: "Notifications", subtitle: "Banners when an agent needs you or a limit runs high.") {
                Section { SetupNotificationRow(settings: settings, access: notificationAccess) }
            }
        case .done:
            SetupPage(title: "All set", subtitle: "You can change any of this in Settings.") {
                Section {
                    ForEach(SetupChecklist.items(settings: settings, permission: notificationAccess.permission,
                                                 helper: CommandLineToolSettings.helperURL), id: \.title) { item in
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
        }
    }
}

/// A page title and one line, then grouped settings rows.
private struct SetupPage<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.bold())
                Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 8)
            .fixedSize(horizontal: false, vertical: true)
            Form { content }
                .formStyle(.grouped)
                .padding(.bottom, 8)
        }
    }
}

/// Accounts page: two per provider. Detected accounts show "Found" but start off, because
/// turning one on starts its probe.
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
            if settings.codex2Enabled {
                AccountStatusRow(status: Codex2Status.resolve(
                    problem: codexProblem, folderExists: settings.codex2FolderURL.map(UsageSetupCheck.directoryExists) ?? false,
                    row: codex.row(for: .codex2), folderText: settings.codex2Folder, age: codex.age(.codex2)
                ), enabled: true)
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
            if settings.claude2Enabled {
                AccountStatusRow(status: Claude2Status.resolve(
                    problem: claudeProblem, folderExists: settings.claude2FolderURL.map(UsageSetupCheck.directoryExists) ?? false,
                    row: claude2.row, isPaused: claude2.isPausedAfterActivity,
                    sameLogin: ClaudeUsageRow.isSameLogin(claude.row, claude2.row),
                    folderText: settings.claude2Folder, age: claude2.age
                ), enabled: true)
            }
        } header: {
            Text("Claude")
        } footer: {
            if settings.allAccountsOff {
                Text("Usage stays hidden; agent tracking and keep-awake still work.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .onAppear {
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

/// The setup switch shares Settings' master preference and asks macOS when enabled.
struct SetupNotificationRow: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var access: NotificationAccess

    @discardableResult
    static func setEnabled(_ enabled: Bool, settings: SettingsStore, access: NotificationAccess) -> Task<Void, Never>? {
        settings.notificationsEnabled = enabled
        return enabled && access.permission == .notAllowedYet ? access.allow() : nil
    }

    var body: some View {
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
    private let setPolicy: (NSApplication.ActivationPolicy) -> Void
    private let presentWindow: (NSWindow) -> Void

    init(settings: SettingsStore, notificationAccess: NotificationAccess, environment: SetupEnvironment = SetupEnvironment(),
         openSettings: @escaping () -> Void,
         setPolicy: @escaping (NSApplication.ActivationPolicy) -> Void = { _ = NSApp.setActivationPolicy($0) },
         presentWindow: @escaping (NSWindow) -> Void = { SettingsWindowController.present($0) }) {
        flow = SetupFlow(settings: settings)
        self.setPolicy = setPolicy
        self.presentWindow = presentWindow
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "Set Up Vigil"
        let host = NSHostingController(rootView: SetupView(
            flow: flow, settings: settings, notificationAccess: notificationAccess,
            environment: environment, openSettings: openSettings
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
        if !window.isVisible { flow.restart() }
        setPolicy(.regular)
        presentWindow(window)
    }

    func windowWillClose(_ notification: Notification) {
        window?.makeFirstResponder(nil)
        flow.windowClosed()
        setPolicy(.accessory)
    }
}
