import Combine
import Foundation

/// The panel popover's presentation bookkeeping (1.0e), kept free of AppKit so it can be tested.
///
/// - Each accepted open gets a generation; its user-initiated refresh starts once, in
///   `popoverDidShow`, and never after a close, right-click handoff or termination.
/// - A left press on the status button deactivates Vigil, which closes the transient popover
///   at mouse-down; the same press's action reaches the button with the panel already
///   closed. macOS can deliver a held press to the button again (with a new mouse-down
///   count), so a press is identified by the left-mouse-up count before its release: each
///   press acts at most once, and the press that opened the panel never closes it.
public struct PopoverLifecycle: Equatable, Sendable {
    public private(set) var generation = 0
    public private(set) var isShown = false
    public private(set) var isClosing = false
    private var refreshPending: Int?
    private var reopenPending = false
    public private(set) var reopenViaShortcut = false
    private var focusHeadlineOnShow = false
    public private(set) var settingsPending = false
    private var handledPress: UInt32?
    private var openedByPress: UInt32?
    /// Uptime until which the next primary mouse click is the press that closed the panel.
    private var resignCloseDeadline: TimeInterval?

    /// How long after a resign-active close over the icon its click still counts as the closing press.
    public static let resignCloseWindow: TimeInterval = 0.5

    public init() {}

    /// An accepted open request. The returned generation identifies this presentation.
    @discardableResult
    public mutating func willOpen(viaShortcut: Bool = false) -> Int {
        focusHeadlineOnShow = viaShortcut
        resignCloseDeadline = nil
        generation += 1
        isClosing = false
        refreshPending = generation
        reopenPending = false
        return generation
    }

    /// Consumed once after showing; other open paths never inherit shortcut focus.
    public mutating func takeHeadlineFocus() -> Bool {
        defer { focusHeadlineOnShow = false }
        return focusHeadlineOnShow
    }

    /// The popover finished showing. True exactly once per accepted open: start its refresh.
    public mutating func didShow() -> Bool {
        isShown = true
        guard refreshPending == generation else { return false }
        refreshPending = nil
        return true
    }

    /// The popover began closing, by any route. `press` is set when a left press is in progress.
    public mutating func didClose(press: UInt32?) {
        isShown = false
        invalidate()
        isClosing = true
        if let press { handledPress = press }
        openedByPress = nil
    }

    /// A left press on the status button while the panel is shown. With a child popup open,
    /// AppKit can start the panel's close after the press action; recording the press here
    /// keeps that action from reopening the panel.
    public mutating func noteStatusPress(press: UInt32) {
        handledPress = press
    }

    /// The panel closed because Vigil resigned active while the pointer was over the status icon.
    /// On some macOS versions the icon's mouse-down never reaches Vigil, so resigning active is
    /// the only sign of that press, and its action arrives ~120 ms later with a new press count.
    public mutating func noteResignCloseOverIcon(now: TimeInterval) {
        resignCloseDeadline = now + Self.resignCloseWindow
    }

    /// True when a primary mouse click at `now` would be swallowed as the resign close's press.
    public func clickFollowsResignClose(now: TimeInterval) -> Bool {
        resignCloseDeadline.map { now < $0 } ?? false
    }

    /// True for the press that opened the shown panel, delivered again: it must not close it.
    public func isOpeningPress(_ press: UInt32) -> Bool {
        openedByPress == press
    }

    /// A mouse-down in another app or on the desktop while the panel is shown closes the panel
    /// and any popup in one step. It never opens anything, so repeated clicks cannot reopen it.
    public func closesOnOutsideClick(alertHoldsPanel: Bool, menuTracking: Bool) -> Bool {
        isShown && !isClosing && !settingsPending && !alertHoldsPanel && !menuTracking
    }

    /// A new primary click during AppKit's close animation is accepted once it finishes.
    public mutating func deferReopen() {
        if isClosing && !settingsPending { reopenPending = true }
    }

    /// What a notification click does with the panel.
    public enum NotificationOpen: Equatable, Sendable {
        /// Show the panel (or keep it shown) and focus the row now.
        case now
        /// A close is in progress: reopen once it finishes, like a status click.
        case afterClose
        /// Settings owns the next presentation.
        case ignore
    }

    /// A notification click shares the status click's close guard, so it never races a close.
    public mutating func notificationOpen() -> NotificationOpen {
        focusHeadlineOnShow = false
        reopenViaShortcut = false
        if settingsPending { return .ignore }
        if isClosing { deferReopen(); return .afterClose }
        return .now
    }

    /// Called by `popoverDidClose`; a menu handoff or termination cancels the request.
    public mutating func didFinishClose() -> Bool {
        isClosing = false
        defer { reopenPending = false }
        return reopenPending
    }

    /// Drops any pending open refresh (a close, the right-click menu handoff, termination).
    public mutating func invalidate() {
        generation += 1
        refreshPending = nil
        reopenPending = false
        reopenViaShortcut = false
        focusHeadlineOnShow = false
    }

    /// Settings owns the next presentation, cancelling refresh and any deferred panel reopen.
    public mutating func requestSettings() {
        invalidate()
        settingsPending = true
    }

    /// What to do when `performClose` returned and the panel is still shown.
    public enum SettingsCloseFallback: Equatable, Sendable {
        /// The close began, or the panel was already closing or closed: `popoverDidClose` presents Settings.
        case none
        /// The close was swallowed (a shown popup): close the popover directly.
        case closeDirectly
        /// An alert holds the panel open: drop the request so every open path works again.
        case dropRequest
    }

    /// Called right after `performClose` for a Settings request. Without this a swallowed or
    /// refused close leaves `settingsPending` set and every open path inert.
    public mutating func settingsCloseFallback(alertHoldsPanel: Bool) -> SettingsCloseFallback {
        guard settingsPending, isShown, !isClosing else { return .none }
        if alertHoldsPanel { settingsPending = false; return .dropRequest }
        return .closeDirectly
    }

    public mutating func takeSettingsRequest() -> Bool {
        defer { settingsPending = false }
        return settingsPending
    }

    /// Keyboard toggles share primary routing but never consume a swallowed mouse press.
    public mutating func plan(for click: StatusItemClick, panelShown: Bool, mouse: Bool, press: UInt32,
                              now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> StatusItemClick.Plan? {
        if mouse { focusHeadlineOnShow = false; reopenViaShortcut = false }
        if settingsPending { return nil }
        // shortcut: non-mouse status-button activation after a non-mouse close is swallowed once; revisit if needed natively.
        if mouse, click == .primary {
            let afterResignClose = clickFollowsResignClose(now: now)
            resignCloseDeadline = nil
            if handledPress == press { return nil }
            handledPress = press
            if afterResignClose { return nil }
        }
        if click == .primary, isClosing {
            deferReopen()
            reopenViaShortcut = !mouse
            return nil
        }
        let plan = click.plan(panelShown: panelShown)
        if mouse, plan.openPanel { openedByPress = press }
        return plan
    }
}

/// Per-presentation values the AppKit host feeds into the one long-lived panel view, so each
/// open can use the current screen without recreating the host or resetting panel state.
@MainActor
public final class PanelPresentation: ObservableObject {
    /// The approved gap kept between the panel and the screen's visible edge.
    public nonisolated static let screenMargin: CGFloat = 24
    /// A floor for tiny visible frames; below it the usage region still scrolls.
    public nonisolated static let minimumHeight: CGFloat = 240

    /// The tallest the panel may grow on the current screen.
    @Published public var maxHeight: CGFloat
    /// True from `popoverDidShow` to `popoverWillClose`: real value changes may animate only then.
    @Published public var isShown = false
    /// Bumped by `popoverDidClose` so the panel can reset its disclosures while hidden.
    @Published public var closeCount = 0
    @Published public var headlineFocusRequest = 0
    /// The current opening's source; unlike view-local state, reset before every show.
    @Published public var openedByShortcut = false
    /// A needs-you notification click asks the panel to show this row; the panel clears it.
    @Published public var focusGroupID: String?
    /// Custom… shows the inline duration row under the Awake line; closing the panel hides it.
    @Published public var showsCustomHold = false

    public init(maxHeight: CGFloat = 720) {
        self.maxHeight = maxHeight
    }

    /// The panel's height cap for a screen whose visible frame is `visibleHeight` points tall.
    public nonisolated static func cap(visibleHeight: CGFloat) -> CGFloat {
        max(minimumHeight, visibleHeight - screenMargin)
    }
}
