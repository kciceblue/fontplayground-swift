import AppKit
import CoreText
import FPCore

/// Drawing and prefetch must request exactly the same font-cache keys.
struct PickerRowMetrics {
    var scale: CGFloat = 1
    var height: CGFloat { 64 * scale }
    var headerHeight: CGFloat { 28 * scale }
    var family: CGFloat { 14 * scale }
    var detail: CGFloat { 11 * scale }
    var sample: CGFloat { 18 * scale }

    struct Labels {
        let namesWidth: CGFloat
        let familyWidth: CGFloat
        let tagWidth: CGFloat
        let namesBaseline: CGFloat
        let tagBaseline: CGFloat
        let sampleBaseline: CGFloat
    }

    func labels(in bounds: CGRect, nativeWidth: CGFloat, tagWidth: CGFloat) -> Labels {
        // A long reason can leave only an ellipsis for each name in a narrow sidebar.
        // At larger sizes use the gap above the sample for a separate tag line.
        let stacked = scale > 1 && tagWidth > 0
        let content = max(0, bounds.width - 16)
        let tag = min(tagWidth, stacked ? content : bounds.width * 0.6)
        let available = max(0, content - (stacked || tag == 0 ? 0 : tag + 10))
        let native = min(available * 0.4, nativeWidth)
        return Labels(
            namesWidth: available, familyWidth: max(0, available - (native > 0 ? native + 8 : 0)),
            tagWidth: tag,
            namesBaseline: bounds.height - (stacked ? 16 : 20) * scale,
            tagBaseline: bounds.height - (stacked ? 32 : 20) * scale,
            sampleBaseline: bounds.height - (stacked ? 54 : 49) * scale)
    }
}

@MainActor final class FontRowCellView: NSTableCellView {
    // A half-viewport scroll redraws some cells with exactly the same text and font.
    // Colour comes from the graphics context, so selection changes can reuse the shaped line.
    private enum LineSlot { case family, sample }
    private var lines: [LineSlot: (font: CTFont, width: CGFloat, line: CTLine)] = [:]
    private var familyCovered = false
    private var nativeCovered = false
    private var row: PickerRow?
    private var language = Languages.language(.any)
    private weak var cache: RowFontCache?
    private var metrics = PickerRowMetrics()
    private(set) var drewInOwnFace = false
    override var isFlipped: Bool { true }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { needsDisplay = true } }

    func configure(row: PickerRow, language: Language, cache: RowFontCache, metrics: PickerRowMetrics) {
        lines.removeAll(keepingCapacity: true)
        self.metrics = metrics
        self.row = row; self.language = language; self.cache = cache
        setAccessibilityElement(true)
        switch row {
        case .header(let header):
            toolTip = header.title
            if #available(macOS 26.0, *) {
                setAccessibilityRole(.headingRole)
            } else {
                setAccessibilityRole(.staticText)
            }
            setAccessibilityLabel(header.accessibilityLabel); setAccessibilityHelp(nil)
        case .family(let family):
            familyCovered = covers(family.family, face: family.face)
            nativeCovered = !family.nativeName.isEmpty && covers(family.nativeName, face: family.face)
            setAccessibilityRole(.cell)
            let label = PickerText.rowAccessibilityLabel(
                family: family.family, nativeName: family.nativeName, inRecipe: family.inRecipe,
                unavailableReason: family.unavailableReason)
            setAccessibilityLabel(label)
            toolTip = metrics.scale > 1 ? label : nil
            setAccessibilityHelp(PickerText.sampleHelp(language.pickerSample))
        }
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drewInOwnFace = false
        guard let row, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState(); defer { context.restoreGState() }
        context.textMatrix = .identity
        context.translateBy(x: 0, y: bounds.height); context.scaleBy(x: 1, y: -1)
        switch row {
        case .header(let header):
            draw(
                header.title, font: systemFont(13 * metrics.scale), x: 8, baseline: 6 * metrics.scale,
                width: bounds.width - 16,
                colour: .secondaryLabelColor, context: context, truncation: .middle)
        case .family(let family):
            let selected = backgroundStyle == .emphasized
            let foreground: NSColor =
                family.unavailableReason != nil
                ? .tertiaryLabelColor : selected ? .alternateSelectedControlTextColor : .labelColor
            let secondary: NSColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
            let tag = family.unavailableReason ?? (family.inRecipe ? PickerText.inYourFont : "")
            let detailFont = family.nativeName.isEmpty && tag.isEmpty ? nil : systemFont(metrics.detail)
            let layout = metrics.labels(
                in: bounds,
                nativeWidth: detailFont.map { family.nativeName.isEmpty ? 0 : width(family.nativeName, font: $0) } ?? 0,
                tagWidth: detailFont.map { tag.isEmpty ? 0 : width(tag, font: $0) } ?? 0)
            let nameFont = labelFont(covered: familyCovered, face: family.face, size: metrics.family)
            draw(
                family.family, font: nameFont, x: 8, baseline: layout.namesBaseline, width: layout.familyWidth,
                colour: foreground, context: context, slot: .family)
            if !family.nativeName.isEmpty {
                let x = 8 + min(layout.familyWidth, width(family.family, font: nameFont)) + 8
                draw(
                    family.nativeName, font: labelFont(covered: nativeCovered, face: family.face, size: metrics.detail),
                    x: x,
                    baseline: layout.namesBaseline, width: layout.namesWidth - (x - 8), colour: secondary,
                    context: context)
            }
            if !tag.isEmpty, let detailFont {
                let tagColour: NSColor =
                    family.unavailableReason != nil ? secondary : selected ? foreground : MixPalette.successText
                draw(
                    tag, font: detailFont, x: bounds.width - 8 - layout.tagWidth, baseline: layout.tagBaseline,
                    width: layout.tagWidth, colour: tagColour, context: context)
            }
            let own = cache?.font(for: family.face, size: metrics.sample)
            drewInOwnFace = own != nil
            draw(
                language.pickerSample, font: own ?? systemFont(metrics.sample), x: 8,
                baseline: layout.sampleBaseline,
                width: bounds.width - 16, colour: own == nil ? secondary : foreground, context: context, slot: .sample)
        }
    }
    private func systemFont(_ size: CGFloat) -> CTFont { CTFontCreateUIFontForLanguage(.system, size, nil)! }
    private func covers(_ text: String, face: FaceRecord) -> Bool {
        TextUtil.visibleScalars(in: text).allSatisfy { face.coverage.contains($0) }
    }
    private func labelFont(covered: Bool, face: FaceRecord, size: CGFloat) -> CTFont {
        if covered, let font = cache?.font(for: face, size: size) { return font }
        return systemFont(size)
    }
    private func line(_ text: String, font: CTFont) -> CTLine {
        CTLineCreateWithAttributedString(
            NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                ]))
    }
    private func width(_ text: String, font: CTFont) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line(text, font: font), nil, nil, nil))
    }
    private func draw(
        _ text: String, font: CTFont, x: CGFloat, baseline: CGFloat, width: CGFloat, colour: NSColor,
        context: CGContext,
        truncation: CTLineTruncationType = .end, slot: LineSlot? = nil
    ) {
        guard width > 0, !text.isEmpty else { return }
        let drawn: CTLine
        if let slot, let cached = lines[slot], cached.font === font, cached.width == width {
            drawn = cached.line
        } else {
            let source = line(text, font: font)
            if CTLineGetTypographicBounds(source, nil, nil, nil) <= Double(width) {
                drawn = source
            } else {
                // At 200% the reserved slot can be narrower than the truncation token.
                guard let shorter = CTLineCreateTruncatedLine(source, Double(width), truncation, line("…", font: font))
                else { return }
                drawn = shorter
            }
            if let slot { lines[slot] = (font, width, drawn) }
        }
        context.setFillColor(colour.cgColor); context.textPosition = CGPoint(x: x, y: baseline);
        CTLineDraw(drawn, context)
    }
}
