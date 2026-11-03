import AppKit
import Combine
import SwiftUI

/// Builds an `NSMenu` from `MenuNode`s (1.0c). Values sit right-aligned in secondary color
/// just before the submenu arrow, as in the Ideate round 4 boards; the right tab stop is
/// measured per menu so every value in it ends on one edge.
@MainActor
enum PanelMenuBuilder {
    private static let valueGap: CGFloat = 24

    static func menu(_ nodes: [MenuNode]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let font = NSFont.menuFont(ofSize: 0)
        let titles = nodes.filter { $0.value != nil }.compactMap(\.title)
        let values = nodes.compactMap(\.value)
        let tabLocation = width(titles, font) + valueGap + width(values, font)
        for node in nodes { menu.addItem(item(node, font: font, tabLocation: tabLocation)) }
        return menu
    }

    private static func width(_ strings: [String], _ font: NSFont) -> CGFloat {
        strings.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
    }

    private static func item(_ node: MenuNode, font: NSFont, tabLocation: CGFloat) -> NSMenuItem {
        switch node {
        case .header(let title):
            return .sectionHeader(title: title)
        case .separator:
            return .separator()
        case .note(let title):
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        case let .item(title, value, checked, shortcut, enabled, toolTip, action):
            let item = ActionMenuItem(title: title, keyEquivalent: shortcut, action: action)
            if !shortcut.isEmpty { item.keyEquivalentModifierMask = .command }
            item.state = checked ? .on : .off
            item.isEnabled = enabled
            item.toolTip = toolTip
            setValue(value, on: item, font: font, tabLocation: tabLocation)
            return item
        case let .submenu(title, value, children):
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu(children)
            setValue(value, on: item, font: font, tabLocation: tabLocation)
            return item
        }
    }

    private static func setValue(_ value: String?, on item: NSMenuItem, font: NSFont, tabLocation: CGFloat) {
        guard let value else { return }
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: tabLocation)]
        let title = NSMutableAttributedString(string: item.title + "\t", attributes: [.font: font, .paragraphStyle: style])
        title.append(NSAttributedString(string: value, attributes: [
            .font: font, .paragraphStyle: style, .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        item.attributedTitle = title
        // VoiceOver reads the plain title; give it the value as well.
        item.setAccessibilityLabel("\(item.title), \(value)")
    }
}

/// A menu item that runs a closure. The menu retains the item, so it can be its own target.
@MainActor
private final class ActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, keyEquivalent: String, action handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}

/// The AppKit view behind a SwiftUI button that a menu pops up from.
@MainActor
final class MenuAnchor: ObservableObject {
    fileprivate weak var view: NSView?
    /// True while this anchor's menu is open, so its button keeps the pressed fill (B47).
    @Published private(set) var isOpen = false

    enum Edge { case leading, trailing }

    /// Pops the menu below the anchor, its leading or trailing edge aligned with the button.
    /// The menu is rebuilt on every open, so its values and checkmarks are always current.
    /// It opens one main-queue turn later, so the held fill draws before the menu tracks.
    func popUp(_ nodes: [MenuNode], aligned edge: Edge) {
        guard view != nil, !isOpen else { return }
        isOpen = true
        DispatchQueue.main.async { [self] in
            tracking {
                guard let view else { return }
                let menu = PanelMenuBuilder.menu(nodes)
                let x = edge == .leading ? 0 : view.bounds.width - menu.size.width
                let y = view.isFlipped ? view.bounds.maxY + 4 : -4
                menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: view)
            }
        }
    }

    /// Runs a blocking menu track with `isOpen` set, clearing it when the menu closes.
    func tracking(_ track: () -> Void) {
        isOpen = true
        defer { isOpen = false }
        track()
    }
}

struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}

/// How a status button click is routed (1.0d). Right click and Control-click open the native
/// menu; an ordinary left click, or keyboard activation with no mouse event, toggles the panel.
public enum StatusItemClick: Equatable, Sendable {
    public static let actionEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseUp]

    case primary
    case secondary

    public init(_ event: NSEvent?) {
        guard let event else { self = .primary; return }
        switch event.type {
        case .rightMouseUp, .rightMouseDown: self = .secondary
        case .leftMouseUp, .leftMouseDown: self = event.modifierFlags.contains(.control) ? .secondary : .primary
        default: self = .primary
        }
    }

    /// What the click does given the panel's state. Only `openPanel` refreshes (panel open is a
    /// user-initiated refresh); the menu path never does.
    public struct Plan: Equatable, Sendable {
        public var closePanel = false
        public var openPanel = false
        public var showMenu = false
    }

    public func plan(panelShown: Bool) -> Plan {
        switch self {
        case .primary: panelShown ? Plan(closePanel: true) : Plan(openPanel: true)
        case .secondary: Plan(closePanel: panelShown, showMenu: true)
        }
    }
}

/// Keeps an open status menu's Refresh row current without rebuilding the tree or moving the
/// selection: on relevant store changes and on a 1 s common-mode timer, so the 15 s cooldown
/// can expire while the menu stays open. Everything stops when the menu closes.
@MainActor
final class StatusMenuSession: NSObject, NSMenuDelegate {
    let menu: NSMenu
    private let refreshState: @MainActor () -> (enabled: Bool, reason: String?)
    private let changes: AnyPublisher<Void, Never>
    private let onOpen: @MainActor () -> Void
    private let onClose: @MainActor () -> Void
    private var timer: Timer?
    private var subscription: AnyCancellable?

    init(
        menu: NSMenu, refreshState: @escaping @MainActor () -> (enabled: Bool, reason: String?),
        changes: AnyPublisher<Void, Never>, onOpen: @escaping @MainActor () -> Void = {},
        onClose: @escaping @MainActor () -> Void
    ) {
        self.menu = menu
        self.refreshState = refreshState
        self.changes = changes
        self.onOpen = onOpen
        self.onClose = onClose
        super.init()
        menu.delegate = self
    }

    var isTracking: Bool { timer != nil }
    var refreshItem: NSMenuItem? { menu.items.first { $0.keyEquivalent == "r" } }

    func menuWillOpen(_ menu: NSMenu) {
        onOpen()
        updateRefreshItem()
        subscription = changes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.updateRefreshItem() } }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateRefreshItem() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        timer?.invalidate()
        timer = nil
        subscription = nil
        onClose()
    }

    func updateRefreshItem() {
        guard let item = refreshItem else { return }
        let state = refreshState()
        if item.isEnabled != state.enabled { item.isEnabled = state.enabled }
        item.toolTip = state.enabled ? nil : state.reason
    }
}
