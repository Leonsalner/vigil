import AppKit

/// Draws a `MenuBarPresentation` into one template image for the native status button (1.0d).
/// Compact by design (user decision 2026-09-28): each slot takes its natural width. Values
/// take their own monospaced-digit width (B48, 2026-10-27), so gaps stay even; only a change
/// in digit count changes width. Freshness never changes width.
@MainActor
public enum MenuBarImageRenderer {
    /// Horizontal padding inside the status button on each side.
    public static let padding: CGFloat = 0
    static let glyphSlot: CGFloat = 16
    static let glyphPointSize: CGFloat = 14
    static let fieldGap: CGFloat = 3
    static let slotGap: CGFloat = 8
    static let markSize: CGFloat = 13
    static let modelNameWidth: CGFloat = 64
    static let markerSize: CGFloat = 8
    static let secondaryAlpha: CGFloat = 0.6
    static let degradedAlpha: CGFloat = 0.5

    struct Metrics {
        let textFont: NSFont
        let valueFont: NSFont
        let tagFont: NSFont
        let countFont: NSFont
        let countWidth: CGFloat
        let tagWidth: CGFloat
        let separatorWidth: CGFloat
        let plainAccountWidth: [MenuBarProvider: CGFloat]
        /// Claude 2's plain label; Claude alone keeps its own width so today's bar is unchanged.
        let claude2AccountWidth: CGFloat

        init() {
            textFont = .systemFont(ofSize: 12)
            valueFont = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            tagFont = .systemFont(ofSize: 8, weight: .bold)
            countFont = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
            func width(_ strings: [String], _ font: NSFont) -> CGFloat {
                ceil(strings.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0)
            }
            countWidth = width(["99+"], countFont) + 1
            tagWidth = width(["1", "2"], tagFont)
            separatorWidth = width([" · "], textFont)
            plainAccountWidth = [
                .codex: width([AccountRef.codex.defaultName, AccountRef.codex2.defaultName], textFont),
                .claude: width([AccountRef.claude.defaultName], textFont),
                .antigravity: width([AccountRef.antigravity.defaultName], textFont),
                .devin: width([AccountRef.devin.defaultName], textFont),
            ]
            claude2AccountWidth = width([AccountRef.claude.defaultName, AccountRef.claude2.defaultName], textFont)
        }
    }

    static let metrics = Metrics()

    // MARK: Layout

    static func measure(_ string: String, _ font: NSFont) -> CGFloat {
        ceil((string as NSString).size(withAttributes: [.font: font]).width)
    }

    static func labelWidth(_ slot: MenuBarSlot, _ labels: MenuBarLabelStyle, _ marker: MenuBarCodexMarker = .subscript) -> CGFloat {
        switch labels {
        case .marksAndTags:
            markSize + (hasBadge(slot) ? (marker == .badge ? max(0, badgeWidth(slot) - 4) : 1 + badgeWidth(slot)) : 0)
        case .plainText:
            (slot.identity == .provider(slot.provider)) ? measure(slot.accountText, metrics.textFont)
                : slot.accountText == AccountRef.claude2.defaultName ? metrics.claude2AccountWidth
                : plainWidth(slot.provider)
        }
    }

    private static func plainWidth(_ provider: MenuBarProvider) -> CGFloat {
        switch provider {
        case .codex: metrics.plainAccountWidth[.codex]!
        case .claude: metrics.plainAccountWidth[.claude]!
        case .antigravity: metrics.plainAccountWidth[.antigravity]!
        case .devin: metrics.plainAccountWidth[.devin]!
        }
    }

    static func hasBadge(_ slot: MenuBarSlot) -> Bool { slot.tag != nil || slot.tagSymbol != nil }

    /// Default tags keep their shared width; a typed text badge takes at least that.
    static func badgeWidth(_ slot: MenuBarSlot) -> CGFloat {
        if slot.tagSymbol != nil { return badgeSymbolSize }
        guard let tag = slot.tag else { return 0 }
        return max(metrics.tagWidth, measure(tag, metrics.tagFont))
    }

    static let badgeSymbolSize: CGFloat = 7

    static func modelNameWidth(_ name: String) -> CGFloat { min(modelNameWidth, measure(name, metrics.textFont)) }

    static func windowWidth(_ slot: MenuBarSlot) -> CGFloat {
        slot.modelName.map(modelNameWidth) ?? 0
    }

    /// Every value takes only its own width, so no spare space trails a single digit (B48).
    static func valueWidth(_ slot: MenuBarSlot) -> CGFloat {
        measure(slot.valueText, metrics.valueFont)
    }

    static let limitMarkerGap: CGFloat = 1
    static let limitSymbolSize: CGFloat = 10

    static func markerSymbol(_ marker: MenuBarLimitMarker) -> NSImage? {
        NSImage(systemSymbolName: marker.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: limitSymbolSize, weight: .semibold))
    }

    static func markerWidth(_ marker: MenuBarLimitMarker?) -> CGFloat {
        marker.flatMap(markerSymbol) == nil ? 0 : limitMarkerGap + limitSymbolSize
    }

    /// The symbol scaled into the 10 pt box. Inline sits 3 pt low, like the lowered tag text
    /// beside the logo; centered shares the row's midline with the logo.
    static func markerRect(symbolSize: NSSize, x: CGFloat, height: CGFloat, position: MenuBarMarkerPosition) -> NSRect {
        let scale = min(limitSymbolSize / symbolSize.width, limitSymbolSize / symbolSize.height)
        let size = NSSize(width: symbolSize.width * scale, height: symbolSize.height * scale)
        return NSRect(x: x + (limitSymbolSize - size.width) / 2,
                      y: (height - size.height) / 2 - (position == .inline ? limitMarkerInlineDrop : 0),
                      width: size.width, height: size.height)
    }

    static let limitMarkerInlineDrop: CGFloat = 3

    static func slotWidth(_ slot: MenuBarSlot, _ labels: MenuBarLabelStyle, _ marker: MenuBarCodexMarker = .subscript, limitMarker: MenuBarLimitMarker? = nil) -> CGFloat {
        let window = windowWidth(slot)
        return labelWidth(slot, labels, marker) + fieldGap + (window > 0 ? window + fieldGap : 0) + valueWidth(slot)
            + markerWidth(limitMarker)
    }

    static func contentWidth(_ presentation: MenuBarPresentation) -> CGFloat {
        let glyph = presentation.showsStatus ? glyphSlot + (presentation.count == nil ? 0 : metrics.countWidth) : 0
        let separator = presentation.showsStatus && !presentation.slots.isEmpty ? metrics.separatorWidth : 0
        let slots = presentation.slots.reduce(CGFloat.zero) { $0 + slotWidth($1, presentation.labels, presentation.codexMarker, limitMarker: presentation.limitMarker(for: $1)) }
        return ceil(glyph + separator + slots + CGFloat(max(0, presentation.slots.count - 1)) * slotGap)
    }

    /// The status item's explicit length.
    public static func length(for presentation: MenuBarPresentation) -> CGFloat {
        contentWidth(presentation) + 2 * padding
    }

    // MARK: Drawing

    /// A template image sized to the content; the drawing handler renders sharply at the
    /// destination's backing scale.
    /// Draws one provider mark into a rect; production uses the checked-in provider artwork.
    typealias MarkDrawer = (MenuBarProvider, NSRect) -> Void

    public static func image(for presentation: MenuBarPresentation, height: CGFloat) -> NSImage {
        image(for: presentation, height: height, marks: drawMark)
    }

    static func image(for presentation: MenuBarPresentation, height: CGFloat, marks: @escaping MarkDrawer) -> NSImage {
        let size = NSSize(width: contentWidth(presentation), height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            draw(presentation, height: height, marks: marks)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func draw(_ presentation: MenuBarPresentation, height: CGFloat, marks: MarkDrawer) {
        let config = NSImage.SymbolConfiguration(pointSize: glyphPointSize, weight: .regular)
        if presentation.showsStatus, let symbol = NSImage(systemSymbolName: presentation.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) {
            let rect = NSRect(x: (glyphSlot - symbol.size.width) / 2, y: (height - symbol.size.height) / 2,
                              width: symbol.size.width, height: symbol.size.height)
            symbol.draw(in: rect)
        }
        var x = presentation.showsStatus ? glyphSlot : 0
        if presentation.showsStatus, let count = presentation.count {
            text(count, font: metrics.countFont, x: x, width: metrics.countWidth, height: height, align: .left)
            x += metrics.countWidth
        }
        if presentation.showsStatus && !presentation.slots.isEmpty {
            text(" · ", font: metrics.textFont, x: x, width: metrics.separatorWidth, height: height,
                 align: .left, alpha: secondaryAlpha)
            x += metrics.separatorWidth
        }
        for (index, slot) in presentation.slots.enumerated() {
            if index > 0 { x += slotGap }
            drawSlot(slot, labels: presentation.labels, marker: presentation.codexMarker, limitMarker: presentation.limitMarker(for: slot), position: presentation.markerPosition, x: x, height: height, marks: marks)
            x += slotWidth(slot, presentation.labels, presentation.codexMarker, limitMarker: presentation.limitMarker(for: slot))
        }
    }

    private static func drawSlot(
        _ slot: MenuBarSlot, labels: MenuBarLabelStyle, marker: MenuBarCodexMarker, limitMarker: MenuBarLimitMarker?, position: MenuBarMarkerPosition, x start: CGFloat, height: CGFloat, marks: MarkDrawer
    ) {
        var x = start
        switch labels {
        case .marksAndTags:
            NSGraphicsContext.saveGraphicsState()
            if marker == .badge, hasBadge(slot) {
                let clip = NSBezierPath(rect: NSRect(x: x, y: 0, width: markSize, height: height))
                // Default tags keep the 8 pt notch; a wider typed badge widens it.
                let notch = 8 + max(0, badgeWidth(slot) - metrics.tagWidth)
                clip.append(NSBezierPath(roundedRect: NSRect(x: x + markSize - 5, y: (height - markSize) / 2 - 1,
                                                           width: notch, height: 8), xRadius: 2, yRadius: 2))
                clip.windingRule = .evenOdd
                clip.addClip()
            }
            let size = slot.provider == .claude ? markSize - 1 : markSize
            marks(slot.provider, NSRect(x: x + (markSize - size) / 2, y: (height - size) / 2, width: size, height: size))
            NSGraphicsContext.restoreGraphicsState()
            if let tag = slot.tag {
                text(tag, font: metrics.tagFont, x: x + markSize + (marker == .badge ? -4 : 0.5),
                     width: badgeWidth(slot), height: height, align: .left, baselineOffset: -4)
            } else if let name = slot.tagSymbol,
                      let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                          .withSymbolConfiguration(.init(pointSize: badgeSymbolSize - 1, weight: .bold)) {
                let side = badgeSymbolSize
                let scale = min(side / max(symbol.size.width, 1), side / max(symbol.size.height, 1), 1)
                let size = NSSize(width: symbol.size.width * scale, height: symbol.size.height * scale)
                let originX = x + markSize + (marker == .badge ? -4 : 0.5) + (side - size.width) / 2
                let originY = (height - markSize) / 2 - 1 + (side - size.height) / 2
                symbol.draw(in: NSRect(origin: NSPoint(x: originX, y: originY), size: size))
            }
        case .plainText:
            text(slot.accountText, font: metrics.textFont, x: x, width: labelWidth(slot, labels, marker), height: height,
                 align: .left, alpha: secondaryAlpha)
        }
        x += labelWidth(slot, labels, marker) + fieldGap

        let window = windowWidth(slot)
        if let modelName = slot.modelName {
            text(modelName, font: metrics.textFont, x: x, width: window, height: height, align: .left, alpha: secondaryAlpha)
        }
        if window > 0 { x += window + fieldGap }

        let alpha = slot.degraded ? degradedAlpha : 1
        text(slot.valueText, font: metrics.valueFont, x: x, width: valueWidth(slot), height: height,
             align: .left, alpha: alpha)
        if let limitMarker, let symbol = markerSymbol(limitMarker) {
            symbol.isTemplate = true
            symbol.draw(in: markerRect(symbolSize: symbol.size, x: x + valueWidth(slot) + limitMarkerGap, height: height, position: position),
                        from: .zero, operation: .sourceOver, fraction: alpha)
        }
    }

    private static func text(
        _ string: String, font: NSFont, x: CGFloat, width: CGFloat, height: CGFloat,
        align: NSTextAlignment, alpha: CGFloat = 1, baselineOffset: CGFloat = 0
    ) {
        let style = NSMutableParagraphStyle()
        style.alignment = align
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .paragraphStyle: style, .foregroundColor: NSColor.black.withAlphaComponent(alpha),
        ]
        let lineHeight = ceil(font.ascender - font.descender)
        let rect = NSRect(x: x, y: (height - lineHeight) / 2 + baselineOffset, width: width, height: lineHeight)
        (string as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }

    /// Shared compiled provider artwork, always monochrome in the bar.
    static func drawMark(_ provider: MenuBarProvider, in rect: NSRect) {
        ProviderArtwork.mark(provider).draw(in: rect)
    }
}
