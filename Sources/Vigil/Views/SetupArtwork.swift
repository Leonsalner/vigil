import SwiftUI

/// Original Forge flame geometry and palette from `scripts/generate-icon.swift` (1024 canvas
/// converted from bottom-left CoreGraphics coordinates via `y = 1024 - y_cg`).
enum SetupForgeGeometry {
    static let canvasSize: CGFloat = 1024
    static let viewBox = CGRect(x: 290, y: 200, width: 460, height: 600)
    static let seamBaseStrokeWidth: CGFloat = 26
    static let breathingCenter = CGPoint(x: 500, y: 490)
    static let breathingRadius: CGFloat = 185

    static func scale(into rect: CGRect) -> CGFloat {
        guard rect.width > 0, rect.height > 0 else { return 0 }
        return min(rect.width / viewBox.width, rect.height / viewBox.height)
    }

    static func transform(into rect: CGRect) -> CGAffineTransform {
        let s = scale(into: rect)
        let tx = rect.midX - viewBox.midX * s
        let ty = rect.midY - viewBox.midY * s
        return CGAffineTransform(translationX: tx, y: ty).scaledBy(x: s, y: s)
    }

    private static func pt(_ x: CGFloat, _ yCG: CGFloat) -> CGPoint {
        CGPoint(x: x, y: canvasSize - yCG)
    }

    /// Outer silhouette (`scripts/generate-icon.swift:65-77`).
    static func outerCanonicalPath() -> Path {
        var p = Path()
        p.move(to: pt(447, 798))
        p.addCurve(to: pt(607, 637), control1: pt(490, 750), control2: pt(551, 696))
        p.addCurve(to: pt(710, 494), control1: pt(652, 589), control2: pt(697, 544))
        p.addCurve(to: pt(532, 253), control1: pt(733, 405), control2: pt(670, 290))
        p.addCurve(to: pt(473, 258), control1: pt(511, 247), control2: pt(493, 249))
        p.addCurve(to: pt(315, 465), control1: pt(364, 306), control2: pt(303, 378))
        p.addCurve(to: pt(421, 650), control1: pt(324, 529), control2: pt(390, 588))
        p.addCurve(to: pt(447, 798), control1: pt(443, 695), control2: pt(446, 747))
        p.closeSubpath()
        return p
    }

    /// Bright upper plane under the apex (`scripts/generate-icon.swift:80-88`).
    static func brightPlaneCanonicalPath() -> Path {
        var p = Path()
        p.move(to: pt(447, 798))
        p.addCurve(to: pt(607, 637), control1: pt(490, 750), control2: pt(551, 696))
        p.addCurve(to: pt(511, 541), control1: pt(578, 607), control2: pt(543, 573))
        p.addCurve(to: pt(447, 798), control1: pt(494, 627), control2: pt(464, 731))
        p.closeSubpath()
        return p
    }

    /// Shaded lower-right plane (`scripts/generate-icon.swift:91-100`).
    static func lowerPlaneCanonicalPath() -> Path {
        var p = Path()
        p.move(to: pt(511, 541))
        p.addCurve(to: pt(710, 494), control1: pt(569, 525), control2: pt(646, 507))
        p.addCurve(to: pt(532, 253), control1: pt(733, 405), control2: pt(670, 290))
        p.addCurve(to: pt(512, 250), control1: pt(523, 249), control2: pt(517, 250))
        p.addCurve(to: pt(511, 541), control1: pt(512, 339), control2: pt(512, 449))
        p.closeSubpath()
        return p
    }

    /// Thin inner amber seam revealed briefly when the folded planes part or fan.
    static func seamCanonicalPath() -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 455, y: 245))
        p.addCurve(to: CGPoint(x: 511, y: 483), control1: CGPoint(x: 472, y: 345), control2: CGPoint(x: 496, y: 425))
        p.addCurve(to: CGPoint(x: 512, y: 765), control1: CGPoint(x: 512, y: 580), control2: CGPoint(x: 512, y: 680))
        return p
    }
}

/// Exact Forge palette matching `scripts/generate-icon.swift:34-53`.
struct SetupForgePalette: Equatable {
    let flameTopHex: UInt32
    let flameBottomHex: UInt32
    let highlightHex: UInt32
    let facetHex: UInt32
    let seamHex: UInt32

    static let light = SetupForgePalette(
        flameTopHex: 0xFFB238,
        flameBottomHex: 0xF17A18,
        highlightHex: 0xFFD16E,
        facetHex: 0xDD6414,
        seamHex: 0xFFF2C2
    )

    static let dark = SetupForgePalette(
        flameTopHex: 0xFFD17B,
        flameBottomHex: 0xFFAA42,
        highlightHex: 0xFFE1A0,
        facetHex: 0xED8D32,
        seamHex: 0xFFF8DC
    )

    static func forScheme(_ scheme: ColorScheme) -> SetupForgePalette {
        scheme == .dark ? .dark : .light
    }

    var flameTop: Color { Self.color(flameTopHex) }
    var flameBottom: Color { Self.color(flameBottomHex) }
    var highlight: Color { Self.color(highlightHex) }
    var facet: Color { Self.color(facetHex) }
    var seam: Color { Self.color(seamHex) }

    private static func color(_ hex: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

/// Fixed geometry for the persistent setup ornament inside the 480 × 440 window body.
enum SetupOrnamentLayout {
    static let bodyBounds = CGRect(x: 0, y: 0, width: 480, height: 384)
    static let welcomeFlameFrame = CGRect(x: 188, y: 78, width: 104, height: 104)
    static let workingFlameFrame = CGRect(x: 424, y: 20, width: 36, height: 36)
    static let doneMenuBarFrame = CGRect(x: 362, y: 22, width: 98, height: 26)
    static let doneFlameFrame = CGRect(x: 435, y: 26, width: 18, height: 18)

    static let welcomeCopyTopPadding: CGFloat = 196
    static let workingHeaderTrailingClearance: CGFloat = 72
    static let doneHeaderTrailingClearance: CGFloat = 134

    static func flameFrame(for page: SetupFlow.Page) -> CGRect {
        switch page {
        case .welcome: welcomeFlameFrame
        case .done: doneFlameFrame
        default: workingFlameFrame
        }
    }

    static func headerTrailingClearance(for page: SetupFlow.Page) -> CGFloat {
        page == .done ? doneHeaderTrailingClearance : workingHeaderTrailingClearance
    }

    static func isMonochrome(for page: SetupFlow.Page) -> Bool {
        page == .done
    }
}

struct ForgeOuterShape: Shape {
    func path(in rect: CGRect) -> Path {
        SetupForgeGeometry.outerCanonicalPath().applying(SetupForgeGeometry.transform(into: rect))
    }
}

struct ForgeBrightPlaneShape: Shape {
    func path(in rect: CGRect) -> Path {
        SetupForgeGeometry.brightPlaneCanonicalPath().applying(SetupForgeGeometry.transform(into: rect))
    }
}

struct ForgeLowerPlaneShape: Shape {
    func path(in rect: CGRect) -> Path {
        SetupForgeGeometry.lowerPlaneCanonicalPath().applying(SetupForgeGeometry.transform(into: rect))
    }
}

struct ForgeSeamShape: Shape {
    func path(in rect: CGRect) -> Path {
        SetupForgeGeometry.seamCanonicalPath().applying(SetupForgeGeometry.transform(into: rect))
    }
}

/// Decorative Lantern Forge ornament persisting across all six setup pages.
struct SetupForgeOrnament: View {
    let page: SetupFlow.Page
    let motion: SetupMotionController
    let reduceMotion: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let flameFrame = SetupOrnamentLayout.flameFrame(for: page)
        let isDone = SetupOrnamentLayout.isMonochrome(for: page)
        let palette = SetupForgePalette.forScheme(colorScheme)
        let moveAnimation: Animation? = reduceMotion ? nil : SetupMotionPolicy.ornamentMoveAnimation
        let doneStripAnimation: Animation? = reduceMotion ? nil : SetupMotionPolicy.doneStripAnimation

        ZStack(alignment: .topLeading) {
            Color.clear

            // Illustrative miniature menu bar strip strictly inside the Done header.
            SetupDoneMenuBarStrip()
                .frame(width: SetupOrnamentLayout.doneMenuBarFrame.width,
                       height: SetupOrnamentLayout.doneMenuBarFrame.height)
                .scaleEffect(x: isDone ? 1 : 0.72, y: 1, anchor: .trailing)
                .opacity(isDone ? 1 : 0)
                .position(x: SetupOrnamentLayout.doneMenuBarFrame.midX,
                          y: SetupOrnamentLayout.doneMenuBarFrame.midY)
                .animation(doneStripAnimation, value: isDone)

            SetupForgeFlameMark(
                palette: palette,
                isMonochrome: isDone,
                brightPlaneOffset: motion.brightPlaneOffset,
                lowerPlaneOffset: motion.lowerPlaneOffset,
                seamOpacity: motion.seamOpacity,
                isBreathing: motion.isBreathing && page == .welcome && !reduceMotion,
                breathingElapsed: { date in motion.breathingElapsed(at: date) }
            )
            .frame(width: flameFrame.width, height: flameFrame.height)
            .offset(y: page == .welcome ? motion.welcomeLift : 0)
            .scaleEffect(page == .welcome ? motion.welcomeScale : 1)
            .opacity(page == .welcome ? motion.welcomeOpacity : 1)
            .position(x: flameFrame.midX, y: flameFrame.midY)
            .animation(moveAnimation, value: page)
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct SetupForgeFlameMark: View {
    let palette: SetupForgePalette
    let isMonochrome: Bool
    let brightPlaneOffset: CGSize
    let lowerPlaneOffset: CGSize
    let seamOpacity: Double
    let isBreathing: Bool
    let breathingElapsed: (Date) -> TimeInterval

    var body: some View {
        GeometryReader { proxy in
            let rect = CGRect(origin: .zero, size: proxy.size)
            let scale = SetupForgeGeometry.scale(into: rect)
            let transform = SetupForgeGeometry.transform(into: rect)
            let breathCenter = SetupForgeGeometry.breathingCenter.applying(transform)
            let breathRadius = SetupForgeGeometry.breathingRadius * scale

            ZStack {
                // Full-color sculpted Forge body.
                ZStack {
                    ForgeOuterShape()
                        .fill(
                            LinearGradient(
                                colors: [palette.flameTop, palette.flameBottom],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                    ZStack {
                        ForgeSeamShape()
                            .stroke(
                                palette.seam,
                                style: StrokeStyle(
                                    lineWidth: SetupForgeGeometry.seamBaseStrokeWidth * scale,
                                    lineCap: .round,
                                    lineJoin: .round
                                )
                            )
                            .opacity(seamOpacity)

                        ForgeBrightPlaneShape()
                            .fill(palette.highlight)
                            .offset(
                                x: brightPlaneOffset.width * scale,
                                y: brightPlaneOffset.height * scale
                            )

                        ForgeLowerPlaneShape()
                            .fill(palette.facet)
                            .offset(
                                x: lowerPlaneOffset.width * scale,
                                y: lowerPlaneOffset.height * scale
                            )

                        if isBreathing {
                            SetupForgeBreathingGlow(
                                color: palette.seam,
                                center: breathCenter,
                                radius: breathRadius,
                                elapsed: breathingElapsed
                            )
                        }
                    }
                    .clipShape(ForgeOuterShape())
                }
                .opacity(isMonochrome ? 0 : 1)

                // Monochrome template-style silhouette when docked on Done.
                ForgeOuterShape()
                    .fill(Color.primary)
                    .opacity(isMonochrome ? 1 : 0)
            }
        }
    }
}

/// Mounted only while subtle Welcome breathing is active so idle states use zero timeline ticks.
private struct SetupForgeBreathingGlow: View {
    let color: Color
    let center: CGPoint
    let radius: CGFloat
    let elapsed: (Date) -> TimeInterval

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let opacity = SetupMotionPolicy.breathingOpacity(elapsed: elapsed(context.date))
            Circle()
                .fill(
                    RadialGradient(
                        colors: [color.opacity(opacity), color.opacity(0)],
                        center: .center,
                        startRadius: 0,
                        endRadius: max(1, radius)
                    )
                )
                .frame(width: radius * 2, height: radius * 2)
                .position(center)
        }
    }
}

private struct SetupDoneMenuBarStrip: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.11), lineWidth: 1)
            }
            .overlay(alignment: .leading) {
                HStack(spacing: 6) {
                    Capsule().fill(Color.secondary.opacity(0.28)).frame(width: 14, height: 4.5)
                    Capsule().fill(Color.secondary.opacity(0.28)).frame(width: 22, height: 4.5)
                    Capsule().fill(Color.secondary.opacity(0.28)).frame(width: 12, height: 4.5)
                }
                .padding(.leading, 10)
            }
    }
}
