import AppKit
import SwiftUI

/// A press outside the popup that leaves the selection unchanged by its mouse-up (after the
/// click's own action ran) closes the popup: a blank-panel click. A row or ticket click changes
/// the selection, so it never closes the popup it just switched.
struct DetailPopupDismissal<Value: Equatable> {
    private var pressed: Value??

    mutating func mouseDown(inPopup: Bool, selection: Value?) {
        pressed = inPopup ? nil : .some(selection)
    }

    /// True when the popup should close; call after the click's action has run.
    mutating func mouseUp(selection: Value?) -> Bool {
        defer { pressed = nil }
        guard case .some(.some(let before)) = pressed else { return false }
        return selection == before
    }
}

/// One open AppKit popover per account block. Same-account switches replace its content in place;
/// a new opening gets its own host so an animated close cannot tear it down.
@MainActor
final class DetailPopupController: NSObject, NSPopoverDelegate {
    private(set) var popover = NSPopover()
    private var host = NSHostingController(rootView: AnyView(EmptyView()))
    private var presented = false
    private var shown = false
    /// The size last applied to the current popover; a repeated report of it does nothing.
    private(set) var targetSize: CGSize?
    private var monitor: Any?
    private var dismissal = DetailPopupDismissal<QuotaDetailSelection>()
    /// The panel-wide selection, read at press and after release.
    var selection: () -> QuotaDetailSelection? = { nil }
    /// Clears this popup's selection; AppKit closed it, or a blank-panel click did.
    var dismiss: () -> Void = {}
    /// Tests replace this: `NSPopover.show` needs an on-screen window.
    var showPopover: (NSPopover, NSView) -> Void = { $0.show(relativeTo: $1.bounds, of: $1, preferredEdge: .minY) }
    private(set) var isOpen = false

    func update(presented: Bool, content: @autoclosure () -> AnyView, anchor: NSView, animates: Bool) {
        self.presented = presented
        guard presented else { close(); return }
        if isOpen {
            popover.animates = animates
            host.rootView = sized(content())
            return
        }
        guard anchor.window != nil else { return }
        // The previous popover may still be closing. Never reuse its host or its callbacks.
        popover.delegate = nil
        popover = NSPopover()
        shown = false
        targetSize = nil
        host = NSHostingController(rootView: sized(content()))
        host.sizingOptions = []
        popover.contentViewController = host
        popover.behavior = .applicationDefined
        popover.delegate = self
        popover.animates = animates
        isOpen = true
        showPopover(popover, anchor)
        installMonitor()
    }

    func close() {
        presented = false
        removeMonitor()
        if isOpen { isOpen = false; popover.close() }
    }

    /// Feeds the blank-panel dismissal; `afterAction` runs the mouse-up check once the click's own
    /// action has had its turn.
    func handle(_ type: NSEvent.EventType, inPopup: Bool, afterAction: (@escaping @MainActor @Sendable () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }) {
        switch type {
        case .leftMouseDown:
            dismissal.mouseDown(inPopup: inPopup, selection: selection())
        case .leftMouseUp:
            afterAction { [weak self] in
                guard let self, self.isOpen, self.dismissal.mouseUp(selection: self.selection()) else { return }
                popoverLog.debug("detail popup: blank-panel click, closing")
                self.dismiss()
            }
        default:
            break
        }
    }

    /// Applies the content's measured size to `popover` while it is current: at once before it has
    /// shown or with Reduce Motion, otherwise eased with the panes' 0.25 s cross-fade.
    func report(_ size: CGSize, for popover: NSPopover) {
        guard popover === self.popover, size != targetSize else { return }
        targetSize = size
        guard shown, popover.animates else { popover.contentSize = size; return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = PanelMotion.revealDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true
            popover.contentSize = size
        }
    }

    /// The content at its ideal size, top-pinned in a popover of any size, reporting that size.
    /// The popover owns this view, so it is captured weakly.
    private func sized(_ content: AnyView) -> AnyView {
        let popover = popover
        return AnyView(content.fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self, weak popover] size in
                if let popover { self?.report(size, for: popover) }
            }
            // Accept heights below the fixed content's ideal size while the popover grows.
            .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
            .frame(maxWidth: .infinity, alignment: .top))
    }

    func popoverDidShow(_ notification: Notification) {
        if notification.object as? NSPopover === popover { shown = true }
    }

    func popoverDidClose(_ notification: Notification) {
        guard notification.object as? NSPopover === popover else { return }
        isOpen = false
        removeMonitor()
        // Closed by AppKit (anchor gone, Escape) while still selected.
        if presented { presented = false; dismiss() }
    }

    private func installMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handle(event.type, inPopup: event.window != nil && event.window === self.host.view.window)
            }
            return event
        }
    }

    private func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

private struct DetailPopupAnchor<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    @Binding var selection: QuotaDetailSelection?
    let content: () -> Content

    func makeCoordinator() -> DetailPopupController { DetailPopupController() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let controller = context.coordinator
        controller.selection = { selection }
        controller.dismiss = { isPresented = false }
        let animates = !context.environment.accessibilityReduceMotion
        // Defer to after this layout pass: the anchor may not be in its window yet.
        DispatchQueue.main.async {
            controller.update(presented: isPresented, content: AnyView(content()), anchor: view, animates: animates)
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: DetailPopupController) {
        coordinator.close()
    }
}

extension View {
    /// The forecast popup on an AppKit popover we own (B51 U2): it never closes for a click in
    /// the panel that changes the selection, so same-account rows swap content in place.
    func detailPopup<Content: View>(isPresented: Binding<Bool>, selection: Binding<QuotaDetailSelection?>,
                                    @ViewBuilder content: @escaping () -> Content) -> some View {
        background(DetailPopupAnchor(isPresented: isPresented, selection: selection, content: content))
    }
}
