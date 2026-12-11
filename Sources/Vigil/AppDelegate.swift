import AppKit
import SwiftUI
import Combine
import Darwin
import os
import VigilCLICore

/// Privacy-safe presentation diagnostics: `log stream --level debug --predicate 'subsystem == "com.leon.vigil"'`.
let popoverLog = Logger(subsystem: "com.leon.vigil", category: "popover")

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    public var statusItem: NSStatusItem!
    public var popover: NSPopover!
    public let store: ThreadStore
    public let usageStore: CodexUsageStore
    public let claudeUsageStore: ClaudeUsageStore
    public let antigravityUsageStore: AntigravityUsageStore
    public let devinUsageStore: DevinUsageStore
    /// The optional second Claude account (B49); never started while its setting is off.
    public let claude2UsageStore: ClaudeUsageStore
    public private(set) var settings: SettingsStore!
    public private(set) var menuBarPresenter: MenuBarPresenter!
    public private(set) var notificationAccess: NotificationAccess!
    private var notifier: Notifier?
    /// Answers the `vigil` command-line tool (1.1).
    private var cliService: CLIService?

    private var settingsWindow: SettingsWindowController?
    /// The setup assistant (SU1); made on first use.
    private var setupWindow: SetupWindowController?
    private var panelShortcut: PanelShortcutController?
    private var cancellables = Set<AnyCancellable>()
    private var statusMenuSession: StatusMenuSession?
    private var signalSources: [DispatchSourceSignal] = []
    private var lifecycle = PopoverLifecycle()
    let presentation = PanelPresentation()
    /// Builds the panel view, which lives in the popover only while it is open.
    var makePanel: (() -> PanelView)?
    private var mouseDownMonitor: Any?
    /// Installed only while the panel is shown: mouse-downs in other apps or on the desktop.
    private var outsideClickMonitor: Any?
    /// A notification's row to focus once a deferred reopen happens.
    private var pendingFocusGroup: String?

    public init(
        store: ThreadStore,
        usageStore: CodexUsageStore = CodexUsageStore(),
        claudeUsageStore: ClaudeUsageStore = ClaudeUsageStore(),
        claude2UsageStore: ClaudeUsageStore = ClaudeUsageStore(account: .claude2)
    ) {
        self.store = store
        self.usageStore = usageStore
        self.claudeUsageStore = claudeUsageStore
        self.antigravityUsageStore = AntigravityUsageStore(clock: { ContinuousClock.now }, probe: { throw AntigravityUsageError.executableUnavailable })
        self.devinUsageStore = DevinUsageStore(read: { _ in .notSetUp })
        self.claude2UsageStore = claude2UsageStore
        super.init()
    }

    public override init() {
        self.store = ThreadStore()
        let usage = UsageHistory(directory: UsageHistory.defaultDirectory)
        let history = QuotaHistory(fileURL: QuotaHistory.defaultURL, usage: usage, forecaster: QuotaForecaster(usage: usage), writeInterval: 300)
        let lastUsage = LastUsageCache(fileURL: LastUsageCache.defaultURL)
        self.usageStore = CodexUsageStore(history: history, lastUsage: lastUsage)
        self.claudeUsageStore = ClaudeUsageStore(history: history, lastUsage: lastUsage)
        self.antigravityUsageStore = AntigravityUsageStore(history: history, lastUsage: lastUsage)
        self.devinUsageStore = DevinUsageStore(history: history, lastUsage: lastUsage)
        self.claude2UsageStore = ClaudeUsageStore(account: .claude2, history: history, lastUsage: lastUsage)
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        settings = SettingsStore(
            threadStore: store, codexStore: usageStore, claudeStore: claudeUsageStore, claude2Store: claude2UsageStore, antigravityStore: antigravityUsageStore,
            devinStore: devinUsageStore, providerStatus: .live()
        )
        // The system client becomes the notification center's delegate here, before any click arrives.
        let notificationClient = NotificationClients.make()
        notificationClient.onClick = { [weak self] group in self?.openFromNotification(group: group) }
        notificationAccess = NotificationAccess(client: notificationClient)
        usageStore.cliResets.allowForce = { [weak self] in self?.settings.cliResetWithoutAsking == true }
        usageStore.cliResets.accountName = { [weak self] account in
            let ref = AccountRef(account)
            return self?.settings.nicknames[ref] ?? ref.headingTitle
        }
        usageStore.cliResets.post = { [weak self] notification in
            guard self?.notificationAccess.permission == .allowed else { return }
            notificationClient.post(notification)
        }
        usageStore.cliResets.remove = { notificationClient.removeDelivered([$0]) }
        notifier = Notifier(
            threads: store, codex: usageStore, claude: claudeUsageStore, settings: settings,
            presentation: presentation, access: notificationAccess, client: notificationClient
        )
        setupStatusItem()
        setupPopover()
        setupObservers()
        setupSignalHandlers()
        CrashRelaunch.shared.start()
        setupPopoverEvents()
        panelShortcut = PanelShortcutController(settings: settings, registrar: GlobalHotKey()) { [weak self] in
            guard let self, !ModalAlertState.isRunning, NSApp.modalWindow == nil else { return }
            self.routePanelInteraction(.primary, mouse: false, sender: nil)
        }
        store.start()
        usageStore.start()
        claudeUsageStore.start()
        claude2UsageStore.start()
        antigravityUsageStore.start()
        devinUsageStore.start()
        settings.providerStatus.start()
        notifier?.start()
        startCLIService()
        // SU1: a fresh install opens the setup assistant once the status item exists.
        if settings.setupPending {
            DispatchQueue.main.async { [weak self] in self?.showSetup() }
        }
    }

    static func windowActivationPolicy(requested: NSApplication.ActivationPolicy,
                                       otherWindowVisible: Bool) -> NSApplication.ActivationPolicy {
        requested == .regular || otherWindowVisible ? .regular : requested
    }

    private func showSetup() {
        if setupWindow == nil {
            setupWindow = SetupWindowController(
                settings: settings, notificationAccess: notificationAccess,
                openSettings: { [weak self] in self?.showSettings(pane: .keepAwake) },
                setPolicy: { [weak self] policy in
                    _ = NSApp.setActivationPolicy(Self.windowActivationPolicy(
                        requested: policy, otherWindowVisible: self?.settingsWindow?.window?.isVisible == true))
                }
            )
        }
        setupWindow?.show()
    }

    private func startCLIService() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        cliService = CLIService(
            threads: store, codex: usageStore, claude: [claudeUsageStore, claude2UsageStore], antigravity: antigravityUsageStore, devin: devinUsageStore,
            accountFolders: { [weak self] in
                T3Instances.defaultFolders(userHome: home, codex2: self?.settings.codex2FolderURL, claude2: self?.settings.claude2FolderURL)
            }
        )
        cliService?.start()
    }

    /// A notification click opens the panel; a needs-you click also shows that row.
    private func openFromNotification(group: String?) {
        if let group, usageStore.cliResets.notificationClick(group) { return }
        if group == VigilNotification.cancelSleepClick {
            store.releaseSleep.cancelAgentSleep("notification")
            return
        }
        guard !ModalAlertState.isRunning, NSApp.modalWindow == nil else { return }
        switch lifecycle.notificationOpen() {
        case .now:
            if let group { presentation.focusGroupID = group }
            if !popover.isShown { openPanel() }
        case .afterClose:
            pendingFocusGroup = group
        case .ignore:
            break
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.action = #selector(statusItemClicked(_:))
            button.target = self
            button.sendAction(on: StatusItemClick.actionEvents)
            button.setAccessibilityLabel(MenuBarPresentation.accessibilityLabel)
            button.setAccessibilityHelp(MenuBarPresentation.accessibilityHint)
        }
        menuBarPresenter = MenuBarPresenter(
            threads: store, codex: usageStore, claude: claudeUsageStore, settings: settings
        )
        menuBarPresenter.onChange = { [weak self] in self?.render($0) }
        render(menuBarPresenter.presentation)
        menuBarPresenter.start()
    }

    private func setupPopover() {
        let pop = NSPopover()
        pop.behavior = .transient
        pop.delegate = self
        Self.hideArrow(of: pop)
        // The panel sizes itself: 380 pt wide, as tall as its content up to the screen cap,
        // which is recomputed for the status button's screen on every open.
        updateHeightCap()
        makePanel = { [weak self, weak pop, store, usageStore, claudeUsageStore, settings = settings!, presentation] in
            PanelView(
                store: store, usageStore: usageStore, claudeUsageStore: claudeUsageStore, settings: settings,
                presentation: presentation,
                onSizeChange: { size, animated in
                    if let pop { PanelMotion.resize(pop, to: size, animated: animated) }
                },
                openSettings: { self?.showSettings() },
                openAccountsSettings: { self?.showSettings(pane: .accounts) }
            )
        }
        self.popover = pop
        store.showsRelativeTimes = { [weak self] in
            guard let self else { return false }
            return self.popover.isShown || self.settingsWindow?.window?.isVisible == true
        }
        PopoverFrameLog.install { [weak pop] in pop?.contentViewController?.view.window }
    }

    /// Private AppKit property; if a macOS update drops it, the arrow just comes back.
    static func hideArrow(of popover: NSPopover) {
        guard popover.responds(to: NSSelectorFromString("setShouldHideAnchor:")) else { return }
        popover.setValue(true, forKey: "shouldHideAnchor")
    }

    /// A fresh panel, laid out at once so the popover has its size before it appears.
    func installPanel() {
        guard let makePanel else { return }
        let host = NSHostingController(rootView: makePanel())
        host.sizingOptions = []
        popover.contentViewController = host
        host.view.frame.size = NSSize(width: PanelView.width, height: presentation.maxHeight)
        host.view.layoutSubtreeIfNeeded()
    }

    private func updateHeightCap() {
        let visibleHeight = (statusItem.button?.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 744
        let cap = PanelPresentation.cap(visibleHeight: visibleHeight)
        if presentation.maxHeight != cap { presentation.maxHeight = cap }
    }

    /// Desktop clicks that the transient popover misses (1.0e §E).
    private func setupPopoverEvents() {
        // A mouse-down with no window is a click on the desktop wallpaper, which does
        // not activate Finder and so never deactivates Vigil; close the panel for it.
        mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                if event.window == nil, self.popover.isShown {
                    popoverLog.debug("windowless mouse-down: closing")
                    self.popover.performClose(nil)
                }
                // A status-icon press with the panel open closes it now, so a child popup can't
                // delay the close past mouse-up and make that mouse-up reopen the panel.
                if event.type == .leftMouseDown, !event.modifierFlags.contains(.control),
                   event.window != nil, event.window === self.statusItem.button?.window, self.popover.isShown {
                    let press = Self.leftPress()
                    // The press that opened the panel, delivered again, leaves it open.
                    if !self.lifecycle.isOpeningPress(press) {
                        self.lifecycle.noteStatusPress(press: press)
                        popoverLog.debug("status press while shown, press \(press, privacy: .public): closing")
                        self.popover.performClose(nil)
                    }
                }
            }
            return event
        }
        // After a panel menu has tracked, a click in another app deactivates Vigil without the
        // transient popover closing. Close on resign unless the rename alert keeps it.
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.popover.isShown else { return }
                    // A click on the icon may reach Vigil only as this resign; its action follows.
                    let overIcon = self.statusItem.button?.window?.frame.contains(NSEvent.mouseLocation) == true
                    if overIcon { self.lifecycle.noteResignCloseOverIcon(now: ProcessInfo.processInfo.systemUptime) }
                    popoverLog.debug("resigned active while shown: closing, over icon \(overIcon, privacy: .public)")
                    self.popover.performClose(nil)
                }
            }
            .store(in: &cancellables)
    }

    /// One outside click closes the panel and any open popup together. Resigning active alone
    /// misses clicks once a popup has swallowed the first close and Vigil stays inactive.
    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.lifecycle.closesOnOutsideClick(
                    alertHoldsPanel: ModalAlertState.keepsPanelOpen,
                    menuTracking: RunLoop.main.currentMode == .eventTracking
                ) else { return }
                popoverLog.debug("outside mouse-down: closing")
                self.popover.performClose(nil)
                // A shown popup can swallow performClose; the gate already checked the alert hold.
                if self.lifecycle.isShown { self.popover.animates = false; self.popover.close() }
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
    }

    private func setupObservers() {
        // A display or scale change can alter the bar height; redraw at the new size.
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.render(self.menuBarPresenter.presentation)
                if self.popover.isShown { self.updateHeightCap() }
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.store.handleWake()
                self?.usageStore.handleWake()
                self?.claudeUsageStore.handleWake()
                self?.claude2UsageStore.handleWake()
                self?.antigravityUsageStore.handleWake()
                self?.devinUsageStore.handleWake()
                self?.menuBarPresenter.update()
            }
            .store(in: &cancellables)
    }

    private func setupSignalHandlers() {
        for signalNumber in [SIGINT, SIGTERM] {
            Darwin.signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { [weak self] in
                CrashRelaunch.shared.stopForTermination()
                self?.panelShortcut?.stop()
                self?.settingsWindow?.cancelRecording()
                self?.store.closedLid.releaseBlocking()
                self?.store.stop()
                self?.usageStore.stopForTermination()
                self?.claudeUsageStore.stopForTermination()
                self?.claude2UsageStore.stopForTermination()
                self?.antigravityUsageStore.stopForTermination()
                self?.devinUsageStore.stopForTermination()
                self?.flushHistories()
                Darwin.exit(128 + signalNumber)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// The single status item render path: template image, explicit length, tooltip and value.
    private func render(_ presentation: MenuBarPresentation) {
        guard let button = statusItem?.button else { return }
        button.image = MenuBarImageRenderer.image(for: presentation, height: NSStatusBar.system.thickness)
        statusItem.length = MenuBarImageRenderer.length(for: presentation)
        // No tooltip over the open panel; `popoverDidClose` renders it back.
        button.toolTip = popover?.isShown == true ? nil : presentation.tooltip
        button.setAccessibilityValue(presentation.accessibilityValue)
    }

    /// Identifies the current left press: the left-mouse-up count stays the same from a press
    /// to its release, even when macOS delivers a held press again with a new mouse-down count.
    private static func leftPress() -> UInt32 {
        CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseUp)
    }

    @objc public func statusItemClicked(_ sender: Any?) {
        // Accessibility activation has no mouse event and so no press to deduplicate.
        let event = NSApp.currentEvent
        let mouse = event?.type == .leftMouseDown || event?.type == .rightMouseUp
        routePanelInteraction(StatusItemClick(event), mouse: mouse, sender: sender)
    }

    private func routePanelInteraction(_ click: StatusItemClick, mouse: Bool, sender: Any?) {
        let press = Self.leftPress()
        let now = ProcessInfo.processInfo.systemUptime
        let afterResign = mouse && click == .primary && lifecycle.clickFollowsResignClose(now: now)
        let plan = lifecycle.plan(for: click, panelShown: popover.isShown, mouse: mouse, press: press, now: now)
        let result = plan.map { "close \($0.closePanel) open \($0.openPanel) menu \($0.showMenu)" }
            ?? (afterResign ? "no action (the press that closed the panel via resign)" : "no action")
        popoverLog.debug("status click type \(String(describing: NSApp.currentEvent?.type.rawValue), privacy: .public) mouse \(mouse, privacy: .public) press \(press, privacy: .public) closing \(self.lifecycle.isClosing, privacy: .public) settingsPending \(self.lifecycle.settingsPending, privacy: .public) → \(result, privacy: .public)")
        guard let plan else { return }
        if plan.closePanel {
            popover.performClose(sender)
            // A child popup can swallow performClose, just as on the outside-click path.
            if !mouse, popover.isShown, !lifecycle.isClosing, !ModalAlertState.keepsPanelOpen {
                popover.animates = false
                popover.close()
            }
        }
        if plan.openPanel { openPanel(viaShortcut: !mouse) }
        if plan.showMenu {
            // The menu handoff never inherits a pending open refresh.
            lifecycle.invalidate()
            if NSApp.currentEvent?.type == .leftMouseDown {
                DispatchQueue.main.async { [weak self] in self?.showStatusMenu() }
            } else {
                showStatusMenu()
            }
        }
    }

    private func openPanel(viaShortcut: Bool = false) {
        guard let button = statusItem.button else { return }
        lifecycle.willOpen(viaShortcut: viaShortcut)
        presentation.openedByShortcut = viaShortcut
        clearPanelFirstResponder()
        updateHeightCap()
        installPanel()
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func clearPanelFirstResponder() {
        guard let window = popover.contentViewController?.view.window else { return }
        window.initialFirstResponder = nil
        window.makeFirstResponder(nil)
    }

    /// The right-click menu, built from current state and shown below the button. It is never
    /// left assigned to `statusItem.menu`, which would take over left click.
    private func showStatusMenu() {
        guard let button = statusItem.button else { return }
        let codex = usageStore, claude = [claudeUsageStore, claude2UsageStore]
        let nodes = PanelMenus.statusItem(
            store: store, settings: settings,
            canRefresh: UsageRefresh.canRefresh(codex: codex, claude: claude, antigravity: self.antigravityUsageStore, devin: self.devinUsageStore),
            refreshDisabledReason: UsageRefresh.disabledReason(codex: codex, claude: claude, antigravity: self.antigravityUsageStore, devin: self.devinUsageStore),
            // Rechecked at action time: the cooldown or a probe may have changed since.
            refresh: { UsageRefresh.refreshIfAllowed(codex: codex, claude: claude, antigravity: self.antigravityUsageStore, devin: self.devinUsageStore) },
            openSettings: { [weak self] in self?.showSettings() },
            // After the menu finishes tracking, the panel opens with its Custom… row showing.
            custom: { [weak self] in
                DispatchQueue.main.async {
                    guard let self, !self.lifecycle.isClosing else { return }
                    self.presentation.showsCustomHold = true
                    if !self.popover.isShown { self.openPanel() }
                }
            },
            quit: { NSApp.terminate(nil) }
        )
        let menu = PanelMenuBuilder.menu(nodes)
        let changes = Publishers.MergeMany(
            [codex.$rows.map { _ in () }.eraseToAnyPublisher(), antigravityUsageStore.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
             devinUsageStore.objectWillChange.map { _ in () }.eraseToAnyPublisher()]
                + claude.flatMap { store in [
                    store.$row.map { _ in () }.eraseToAnyPublisher(),
                    store.$isPausedAfterActivity.map { _ in () }.eraseToAnyPublisher(),
                ] }
        ).eraseToAnyPublisher()
        let session = StatusMenuSession(
            menu: menu,
            refreshState: {
                (UsageRefresh.canRefresh(codex: codex, claude: claude, antigravity: self.antigravityUsageStore, devin: self.devinUsageStore), UsageRefresh.disabledReason(codex: codex, claude: claude, antigravity: self.antigravityUsageStore, devin: self.devinUsageStore))
            },
            changes: changes,
            onClose: { [weak self] in self?.statusItem.menu = nil }
        )
        statusMenuSession = session
        // Assigned only while this menu is shown, so macOS draws its native highlight; cleared
        // on close so an ordinary left click still toggles the panel. performClick runs the
        // menu's tracking loop and returns once it closes.
        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
        statusMenuSession = nil
    }

    /// Both menus finish tracking before closing the panel and presenting Settings.
    private var requestedSettingsPane: SettingsPane?

    private func showSettings(pane: SettingsPane? = nil) {
        requestedSettingsPane = pane
        lifecycle.requestSettings()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.lifecycle.isClosing { return }
            if self.popover.isShown {
                self.popover.performClose(nil)
                // A shown popup can swallow performClose, and an alert can refuse it.
                if self.lifecycle.settingsCloseFallback(alertHoldsPanel: ModalAlertState.keepsPanelOpen) == .closeDirectly {
                    self.popover.animates = false
                    self.popover.close()
                }
            } else { self.presentPendingSettings() }
        }
    }

    private func presentPendingSettings() {
        guard lifecycle.takeSettingsRequest(), let panelShortcut else { return }
        if settingsWindow == nil { settingsWindow = SettingsWindowController(
            settings: settings, shortcut: panelShortcut, notificationAccess: notificationAccess,
            runSetup: { [weak self] in self?.showSetup() },
            setPolicy: { [weak self] policy in
                _ = NSApp.setActivationPolicy(Self.windowActivationPolicy(
                    requested: policy, otherWindowVisible: self?.setupWindow?.window?.isVisible == true))
            }
        ) }
        if let pane = requestedSettingsPane { settingsWindow?.select(pane) }
        requestedSettingsPane = nil
        settingsWindow?.show()
    }

    func flushHistories() {
        var histories: [QuotaHistory] = []
        for history in [usageStore.history, claudeUsageStore.history, claude2UsageStore.history, antigravityUsageStore.history, devinUsageStore.history].compactMap({ $0 })
        where !histories.contains(where: { $0 === history }) {
            histories.append(history)
            history.flush()
        }
    }

    /// Restores normal sleep before quitting.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        CrashRelaunch.shared.stopForTermination()
        let pending = store.closedLid.releaseForQuit {
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return pending ? .terminateLater : .terminateNow
    }

    public func applicationWillTerminate(_ notification: Notification) {
        // SU1: quitting mid-way counts as done, like closing the window.
        if setupWindow?.window?.isVisible == true { settings.markSetupDone() }
        lifecycle.invalidate()
        panelShortcut?.stop()
        settingsWindow?.cancelRecording()
        if let mouseDownMonitor { NSEvent.removeMonitor(mouseDownMonitor) }
        removeOutsideClickMonitor()
        menuBarPresenter?.stop()
        notifier?.stop()
        cliService?.stop()
        settings?.providerStatus.stop()
        signalSources.forEach { $0.cancel() }
        signalSources.removeAll()
        store.stop()
        usageStore.stopForTermination()
        claudeUsageStore.stopForTermination()
        claude2UsageStore.stopForTermination()
        antigravityUsageStore.stopForTermination()
        devinUsageStore.stopForTermination()
        flushHistories()
    }
}

extension AppDelegate: NSPopoverDelegate {
    public func popoverDidShow(_ notification: Notification) {
        presentation.isShown = true
        statusItem.button?.toolTip = nil
        if let view = popover.contentViewController?.view {
            NSAccessibility.post(element: view, notification: .layoutChanged)
        }
        let startsRefresh = lifecycle.didShow()
        if lifecycle.takeHeadlineFocus() { presentation.headlineFocusRequest += 1 }
        installOutsideClickMonitor()
        popoverLog.debug("didShow, open refresh: \(startsRefresh, privacy: .public)")
        // Opening the panel is a user-initiated refresh (D2 amendment 2026-09-25), started after
        // the show animation so no value changes under it.
        guard startsRefresh, popover.isShown else { return }
        store.pollNow()
        UsageRefresh.userInitiated(codex: usageStore, claude: [claudeUsageStore, claude2UsageStore], antigravity: self.antigravityUsageStore, devin: self.devinUsageStore)
    }

    public func popoverShouldClose(_ popover: NSPopover) -> Bool {
        // A repeat delivery of the press that opened the panel (after activation) never closes it.
        let repeatedOpen = NSApp.currentEvent?.type == .leftMouseDown && lifecycle.isOpeningPress(Self.leftPress())
        let allowed = !ModalAlertState.keepsPanelOpen && !repeatedOpen
        // Close at once, like a menu dismissing: AppKit's ~0.5 s close animation otherwise holds
        // a quick reopen click until it finishes. `openPanel` restores the open animation.
        if allowed { popover.animates = false }
        popoverLog.debug("shouldClose: \(allowed, privacy: .public)")
        return allowed
    }

    /// Recorded when the close begins; a close during a left press marks that press as handled.
    public func popoverWillClose(_ notification: Notification) {
        presentation.openedByShortcut = false
        clearPanelFirstResponder()
        presentation.isShown = false
        usageStore.clearResetResults()
        let press = NSEvent.pressedMouseButtons & 1 != 0 ? Self.leftPress() : nil
        lifecycle.didClose(press: press)
        removeOutsideClickMonitor()
        popoverLog.debug("willClose press \(String(describing: press), privacy: .public)")
    }

    public func popoverDidClose(_ notification: Notification) {
        presentation.showsCustomHold = false
        // Dropped while closed, so store publishes re-render nothing.
        popover.contentViewController = nil
        if let menuBarPresenter { render(menuBarPresenter.presentation) }
        let reopen = lifecycle.didFinishClose()
        let focusGroup = pendingFocusGroup
        pendingFocusGroup = nil
        if lifecycle.settingsPending {
            DispatchQueue.main.async { [weak self] in self?.presentPendingSettings() }
            return
        }
        popoverLog.debug("didClose, deferred reopen: \(reopen, privacy: .public)")
        guard reopen else { return }
        let generation = lifecycle.generation
        let viaShortcut = lifecycle.reopenViaShortcut
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lifecycle.generation == generation, !self.popover.isShown else { return }
            if let focusGroup { self.presentation.focusGroupID = focusGroup }
            self.openPanel(viaShortcut: viaShortcut)
        }
    }
}
