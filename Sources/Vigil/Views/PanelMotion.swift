import SwiftUI
import AppKit

/// AppKit's standard ring for the headline's custom (bezel-free) button style.
struct PanelFocusRing: NSViewRepresentable {
    func makeNSView(context: Context) -> RingView { RingView() }
    func updateNSView(_ view: RingView, context: Context) {}

    final class RingView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSGraphicsContext.saveGraphicsState()
            NSFocusRingPlacement.only.set()
            NSColor.black.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 4),
                         xRadius: PanelHoverStyle.cornerRadius, yRadius: PanelHoverStyle.cornerRadius).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

/// The shortcut-open ring, shown only while the panel's window is key in the active app.
/// `controlActiveState` never reports `.active` there (only `.key` or `.inactive`), so it reads
/// `appearsActive`.
struct ShortcutFocusRing: View {
    let visible: Bool
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        if visible && appearsActive {
            PanelFocusRing()
                .padding(-4)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// The layout height and its clip advance together; the text never slides across a neighbour.
/// Keep the content mounted and change `progress` in an animation: SwiftUI lays out the end
/// state once and animates the rows' frames and clip, while AppKit eases the popover edge
/// (`PanelMotion.resize`). Not Animatable: that re-laid out the whole panel and resized its
/// window every frame. An insert/remove transition would snap the edge.
struct PanelRowReveal: ViewModifier {
    var progress: CGFloat
    /// The thread list only clips; single rows also fade.
    var fades = true
    func body(content: Content) -> some View {
        PanelRowRevealLayout(progress: progress) { content }
            .clipped()
            .opacity(fades ? progress : 1)
    }
}

struct PanelRowRevealLayout: Layout {
    var progress: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(.init(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: size.height * progress)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: .init(width: bounds.width, height: nil))
    }
}

/// The approved panel motion (1.0 Ideate log): a spring for real value changes, a shared curve
/// for disclosures and the popover edge, and a quick hover/press fill. Reduce Motion makes changes
/// immediate; the popover's own animation is set in AppKit.
enum PanelMotion {
    static let spring = Animation.spring(response: 0.35, dampingFraction: 1.0)
    /// Use the edge's exact curve: even a small spring-fit error leaves a visible gap on tall reveals.
    static let reveal: Animation = {
        let c = edgeControlPoints
        return .timingCurve(Double(c.0), Double(c.1), Double(c.2), Double(c.3), duration: revealDuration)
    }()
    static let revealDuration: TimeInterval = 0.25
    static let hover = Animation.easeOut(duration: 0.12)
    static let hoverFill = 0.08
    static let pressFill = 0.12

    /// Shared cubic for SwiftUI rows and the AppKit edge; matching progress is independent of reveal height.
    static let edgeControlPoints: (Float, Float, Float, Float) = (0.14, 0, 0.24, 1)

    /// One size per layout change; AppKit eases the panel edge over `revealDuration`. Instant when `animated` is false.
    @MainActor
    static func resize(_ popover: NSPopover, to size: CGSize, animated: Bool) {
        guard popover.contentSize != size else { return }
        let wasAnimating = popover.animates
        popover.animates = animated
        defer { popover.animates = wasAnimating }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? revealDuration : 0
            let c = edgeControlPoints
            context.timingFunction = CAMediaTimingFunction(controlPoints: c.0, c.1, c.2, c.3)
            context.allowsImplicitAnimation = animated
            popover.contentSize = size
        }
    }

    /// Popup pane switch: in and out cross-fade together on the popup resize's curve; Reduce Motion keeps a brief one.
    static func paneFade(reduceMotion: Bool) -> Animation { .easeInOut(duration: reduceMotion ? 0.08 : revealDuration) }
}

/// A plain key rather than `@Entry`: the Command Line Tools build has no SwiftUI macro plugin (D5).
private struct PanelValueMotionKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True while the panel is on screen (after `popoverDidShow`) and Reduce Motion is off.
    var panelValueMotion: Bool {
        get { self[PanelValueMotionKey.self] }
        set { self[PanelValueMotionKey.self] = newValue }
    }
}

/// A displayed value and what it belongs to. Only a fresh reading of the same thing that
/// differs from what is on screen animates: never the first render, an unchanged poll, a
/// stale or retained value, an account swap, or anything while the panel is hidden.
struct AcceptedValue: Equatable {
    let identity: String
    let value: Double
    var isFresh = true

    static func animates(from old: AcceptedValue, to new: AcceptedValue, motionEnabled: Bool) -> Bool {
        motionEnabled && old.identity == new.identity && new.isFresh && old.value != new.value
    }
}

/// Renders `content` with the value on screen, moving to a new value with the spring only when
/// `AcceptedValue.animates` allows it.
struct AcceptedValueReader<Content: View>: View {
    let value: AcceptedValue
    @ViewBuilder let content: (Double) -> Content
    @State private var shown: Double?
    @Environment(\.panelValueMotion) private var motionEnabled

    var body: some View {
        content(shown ?? value.value)
            .onChange(of: value) { old, new in
                if AcceptedValue.animates(from: old, to: new, motionEnabled: motionEnabled) {
                    withAnimation(PanelMotion.spring) { shown = new.value }
                } else {
                    var immediate = Transaction()
                    immediate.disablesAnimations = true
                    withTransaction(immediate) { shown = new.value }
                }
            }
    }
}

/// The panel's one hover/press style (B47). The style owns the hit shape, so hover and click
/// always cover the same region as the highlight:
/// - `.row`: full width; highlight and hit area outset past the label (6pt sideways, 4pt
///   vertically by default) without changing layout.
/// - `.control`: highlight and hit area at least 28×28, centred on the label, outside layout.
/// `held` keeps the pressed fill while the control's menu or popup is open. Under Reduce Motion
/// the fills still show, without the fade.
struct PanelHoverStyle: ButtonStyle {
    enum Shape: Equatable {
        case row(outset: CGSize)
        case control
    }

    static let cornerRadius: CGFloat = 6
    static let rowOutset = CGSize(width: 6, height: 4)
    static let controlMinSize: CGFloat = 28

    let shape: Shape
    var held = false

    static func row(outset: CGSize = rowOutset, held: Bool = false) -> Self {
        Self(shape: .row(outset: outset), held: held)
    }

    static func control(held: Bool = false) -> Self {
        Self(shape: .control, held: held)
    }

    static func fill(enabled: Bool, pressed: Bool, held: Bool, hovering: Bool) -> Double {
        guard enabled else { return 0 }
        if pressed || held { return PanelMotion.pressFill }
        return hovering ? PanelMotion.hoverFill : 0
    }

    func makeBody(configuration: Configuration) -> some View {
        PanelHoverBody(configuration: configuration, shape: shape, held: held)
    }

    private struct PanelHoverBody: View {
        let configuration: ButtonStyleConfiguration
        let shape: Shape
        let held: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var fill: Double {
            PanelHoverStyle.fill(enabled: isEnabled, pressed: configuration.isPressed, held: held, hovering: hovering)
        }

        var body: some View {
            switch shape {
            case .row(let outset):
                configuration.label
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        highlight
                            .padding(.horizontal, -outset.width)
                            .padding(.vertical, -outset.height)
                            .contentShape(Rectangle())
                            .onHover { hovering = $0 }
                    }
                    .modifier(FillMotion(fill: fill, held: held, hovering: $hovering, reduceMotion: reduceMotion))
            case .control:
                configuration.label
                    .background {
                        highlight
                            .frame(minWidth: PanelHoverStyle.controlMinSize, minHeight: PanelHoverStyle.controlMinSize)
                            .contentShape(Rectangle())
                            .onHover { hovering = $0 }
                    }
                    .modifier(FillMotion(fill: fill, held: held, hovering: $hovering, reduceMotion: reduceMotion))
            }
        }

        private var highlight: some View {
            RoundedRectangle(cornerRadius: PanelHoverStyle.cornerRadius)
                .fill(Color.primary.opacity(fill))
        }
    }

    /// Eases the fill; when a menu or popup lets go, hover is cleared because the control never
    /// saw the pointer leave while the menu tracked.
    private struct FillMotion: ViewModifier {
        let fill: Double
        let held: Bool
        @Binding var hovering: Bool
        let reduceMotion: Bool

        func body(content: Content) -> some View {
            content
                .animation(reduceMotion ? nil : PanelMotion.hover, value: fill)
                .onChange(of: held) { _, isHeld in if !isHeld { hovering = false } }
        }
    }
}
