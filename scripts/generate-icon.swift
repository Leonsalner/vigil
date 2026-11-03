// Vigil app icon generator.
//
// Original artwork ("The Forge"): a broad, sculpted flame with a left-leaning apex and
// two folded interior planes, hand-authored as Bézier paths for Vigil (drafted by an
// Astra GPT-6 design worker and chosen by the user in 1.0f). No SF Symbols, symbol
// exports, font glyphs or traced outlines are used. Runs with the Command Line Tools:
// `swift scripts/generate-icon.swift <light|dark> <output.png>` writes a 1024×1024
// sRGB PNG with alpha and exits nonzero on any failure.

import AppKit
import CoreGraphics

let canvas = 1024

struct Palette {
    let tileTop: CGColor
    let tileBottom: CGColor
    let tileEdge: CGColor
    let flameTop: CGColor
    let flameBottom: CGColor
    let highlight: CGColor
    let facet: CGColor
}

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

let palettes: [String: Palette] = [
    "light": Palette(
        tileTop: rgb(0xFFFFFF),
        tileBottom: rgb(0xECECEF),
        tileEdge: rgb(0x28212F, 0.06),
        flameTop: rgb(0xFFB238),
        flameBottom: rgb(0xF17A18),
        highlight: rgb(0xFFD16E),
        facet: rgb(0xDD6414)
    ),
    "dark": Palette(
        tileTop: rgb(0x2C2138),
        tileBottom: rgb(0x120C1A),
        tileEdge: rgb(0xFFFFFF, 0.09),
        flameTop: rgb(0xFFD17B),
        flameBottom: rgb(0xFFAA42),
        highlight: rgb(0xFFE1A0),
        facet: rgb(0xED8D32)
    ),
]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("generate-icon: \(message)\n".utf8))
    exit(1)
}

// Coordinates are in the 1024 canvas with the origin at the bottom left.

func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

/// Outer silhouette. It carries the identity at small sizes where the planes vanish.
func flamePath() -> CGPath {
    let p = CGMutablePath()
    p.move(to: point(447, 798))
    p.addCurve(to: point(607, 637), control1: point(490, 750), control2: point(551, 696))
    p.addCurve(to: point(710, 494), control1: point(652, 589), control2: point(697, 544))
    p.addCurve(to: point(532, 253), control1: point(733, 405), control2: point(670, 290))
    p.addCurve(to: point(473, 258), control1: point(511, 247), control2: point(493, 249))
    p.addCurve(to: point(315, 465), control1: point(364, 306), control2: point(303, 378))
    p.addCurve(to: point(421, 650), control1: point(324, 529), control2: point(390, 588))
    p.addCurve(to: point(447, 798), control1: point(443, 695), control2: point(446, 747))
    p.closeSubpath()
    return p
}

/// Bright plane under the apex.
func brightPlanePath() -> CGPath {
    let p = CGMutablePath()
    p.move(to: point(447, 798))
    p.addCurve(to: point(607, 637), control1: point(490, 750), control2: point(551, 696))
    p.addCurve(to: point(511, 541), control1: point(578, 607), control2: point(543, 573))
    p.addCurve(to: point(447, 798), control1: point(494, 627), control2: point(464, 731))
    p.closeSubpath()
    return p
}

/// Shaded lower-right plane.
func lowerPlanePath() -> CGPath {
    let p = CGMutablePath()
    p.move(to: point(511, 541))
    p.addCurve(to: point(710, 494), control1: point(569, 525), control2: point(646, 507))
    p.addCurve(to: point(532, 253), control1: point(733, 405), control2: point(670, 290))
    p.addCurve(to: point(512, 250), control1: point(523, 249), control2: point(517, 250))
    p.addCurve(to: point(511, 541), control1: point(512, 339), control2: point(512, 449))
    p.closeSubpath()
    return p
}

func render(_ palette: Palette) -> CGImage {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: 0,
              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          )
    else { fail("cannot create \(canvas)×\(canvas) bitmap context") }
    ctx.setShouldAntialias(true)

    func verticalGradient(in path: CGPath, _ top: CGColor, _ bottom: CGColor,
                          from y0: CGFloat, to y1: CGFloat) {
        guard let gradient = CGGradient(colorsSpace: space, colors: [bottom, top] as CFArray,
                                        locations: [0, 1])
        else { fail("cannot create gradient") }
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        ctx.drawLinearGradient(gradient, start: point(512, y0), end: point(512, y1),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }

    func fill(_ path: CGPath, _ color: CGColor) {
        ctx.addPath(path)
        ctx.setFillColor(color)
        ctx.fillPath()
    }

    // macOS icon grid: 824 pt tile centred in the 1024 canvas.
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 186, cornerHeight: 186, transform: nil)

    // Soft, close contact shadow under the tile only.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -5), blur: 12, color: rgb(0x000000, 0.14))
    fill(tile, palette.tileBottom)
    ctx.restoreGState()

    verticalGradient(in: tile, palette.tileTop, palette.tileBottom, from: 100, to: 924)

    // Hairline edge inside the tile.
    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    ctx.addPath(tile)
    ctx.setStrokeColor(palette.tileEdge)
    ctx.setLineWidth(2)
    ctx.strokePath()
    ctx.restoreGState()

    let flame = flamePath()
    verticalGradient(in: flame, palette.flameTop, palette.flameBottom, from: 250, to: 798)
    ctx.saveGState()
    ctx.addPath(flame)
    ctx.clip()
    fill(brightPlanePath(), palette.highlight)
    fill(lowerPlanePath(), palette.facet)
    ctx.restoreGState()

    guard let image = ctx.makeImage() else { fail("cannot finalise bitmap") }
    return image
}

let args = CommandLine.arguments
guard args.count == 3, let palette = palettes[args[1]] else {
    fail("usage: generate-icon.swift <light|dark> <output.png>")
}
let output = URL(fileURLWithPath: args[2])

let rep = NSBitmapImageRep(cgImage: render(palette))
guard let png = rep.representation(using: .png, properties: [:]) else { fail("PNG encoding failed") }
do {
    try png.write(to: output, options: .atomic)
} catch {
    fail("cannot write \(output.path): \(error.localizedDescription)")
}

// Decode what was written and confirm its pixel size.
guard let written = NSBitmapImageRep(data: (try? Data(contentsOf: output)) ?? Data()),
      written.pixelsWide == canvas, written.pixelsHigh == canvas, written.hasAlpha
else { fail("\(output.path) is not a \(canvas)×\(canvas) PNG with alpha") }
