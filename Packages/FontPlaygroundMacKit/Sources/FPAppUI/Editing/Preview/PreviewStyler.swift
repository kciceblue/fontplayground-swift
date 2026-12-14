import AppKit
import CoreText
import FPCore
import FPMacServices
import os

@MainActor final class PreviewStyler: NSObject, NSTextStorageDelegate {
    private struct ParagraphRuns {
        var length: Int
        var runs: [(range: NSRange, source: Int?)]
    }
    private weak var textView: PreviewTextView?
    private let renderer: any FontRendering
    private(set) var configuration: PreviewConfiguration {
        // Set on every apply(_:), including its colour-only early return in .empty and .built, so the text view's
        // VoiceOver attribution never describes a configuration other than the one drawn.
        didSet { textView?.attributionConfiguration = configuration }
    }
    private let recordsHistory: Bool
    private var isRestyling = false
    private var sources: [UInt32: Int] = [:]
    private var attributes: [[NSAttributedString.Key: Any]] = []
    private var missing: [NSAttributedString.Key: Any] = [:]
    private var cachedParagraphs: [ParagraphRuns]?
    private var cachedLength = 0
    private var displayedFonts: [RenderedFont] = []
    private var failedPaths = Set<String>()
    private(set) var restyledRanges: [NSRange] = []
    private(set) var fontRebuildCount = 0
    private(set) var sourceLookupCount = 0
    private(set) var sourceCacheClearCount = 0
    private(set) var runComputeCount = 0
    private let signposter = OSSignposter(subsystem: AppLog.subsystem, category: "Preview")
    init(
        textView: PreviewTextView, renderer: any FontRendering, configuration: PreviewConfiguration,
        recordsHistory: Bool = false
    ) {
        self.textView = textView
        self.renderer = renderer
        self.configuration = configuration
        self.recordsHistory = recordsHistory
        super.init()
        textView.attributionConfiguration = configuration
        rebuildFonts()
        textView.textStorage?.delegate = self
        restyleAll()
    }
    func resetRestyleLog() { restyledRanges = [] }
    private var displayedFontsAreCurrent: Bool {
        let expectedCount = configuration.isBuilt ? 1 : (configuration.mix?.fonts.count ?? 0)
        return displayedFonts.count == expectedCount && displayedFonts.allSatisfy(\.isFileCurrent)
    }
    func revalidateDisplayedFonts() {
        guard !displayedFontsAreCurrent else { return }
        rebuildFonts()
        reapplyAttributes()
    }
    func apply(_ configuration: PreviewConfiguration) {
        let previous = self.configuration
        guard previous != configuration else { return }
        let interval = signposter.beginInterval("PreviewModeChange")
        defer { signposter.endInterval("PreviewModeChange", interval) }
        self.configuration = configuration
        if !previous.mode.hasSameRouting(as: configuration.mode) {
            sources = [:]
            sourceCacheClearCount += 1
            cachedParagraphs = nil
            cachedLength = 0
            rebuildFonts()
            restyleAll()
            return
        }
        if previous.mode == configuration.mode && previous.pointSize == configuration.pointSize {
            // A colour update can also flush a zoom back to its starting size. Check the actual drawing,
            // even for a built output replaced with another font covering the same characters.
            guard displayedFontsAreCurrent else {
                rebuildFonts()
                reapplyAttributes()
                return
            }
            guard configuration.mix != nil else { return }
            updateDisplayAttributes()
            reapplyDisplayAttributes()
            return
        }
        // Routing is unchanged, so sources and cached runs stay valid across size, scale, weight, and base-index edits.
        rebuildFonts()
        reapplyAttributes()
    }
    func apply(_ configuration: PreviewConfiguration, replacingText: () -> Void) {
        let previous = self.configuration
        let interval = signposter.beginInterval("PreviewModeChange")
        defer { signposter.endInterval("PreviewModeChange", interval) }
        let wasRestyling = isRestyling
        do {
            isRestyling = true
            defer { isRestyling = wasRestyling }
            replacingText()
        }
        cachedParagraphs = nil
        cachedLength = 0
        if previous != configuration {
            self.configuration = configuration
            if !previous.mode.hasSameRouting(as: configuration.mode) {
                sources = [:]
                sourceCacheClearCount += 1
                rebuildFonts()
            } else if previous.mode != configuration.mode || previous.pointSize != configuration.pointSize {
                rebuildFonts()
            } else if !displayedFontsAreCurrent {
                rebuildFonts()
            } else if configuration.mix != nil {
                updateDisplayAttributes()
            }
        } else if !displayedFontsAreCurrent {
            rebuildFonts()
        }
        restyleAll()
    }
    nonisolated func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange, changeInLength delta: Int
    ) {
        MainActor.assumeIsolated {
            guard let textStorage = self.textView?.textStorage, !isRestyling,
                editedMask.contains(.editedCharacters) || editedMask.contains(.editedAttributes)
            else {
                return
            }
            let interval = signposter.beginInterval("PreviewRestyle")
            defer { signposter.endInterval("PreviewRestyle", interval) }
            // Clamp location and length separately: NSIntersectionRange turns an empty range at the very end into
            // {0, 0}, so deleting the last characters would restyle and re-cache the first paragraph instead.
            let length = textStorage.length, location = min(editedRange.location, length)
            var edited = NSRange(location: location, length: min(editedRange.length, length - location))
            // Include the start of the suffix. After inserting a paragraph break, leading spaces
            // there take their font from the next visible scalar, even though their text didn't change.
            if editedMask.contains(.editedCharacters), NSMaxRange(edited) < length { edited.length += 1 }
            let range = (textStorage.string as NSString).paragraphRange(for: edited)
            restyle(range, delta: editedMask.contains(.editedCharacters) ? delta : 0)
        }
    }
    private func source(_ scalar: Unicode.Scalar) -> Int? {
        if let cached = sources[scalar.value] { return cached < 0 ? nil : cached }
        sourceLookupCount += 1
        let value = configuration.source(of: scalar)
        sources[scalar.value] = value ?? -1
        return value
    }
    private func rebuildFonts() {
        fontRebuildCount += 1
        displayedFonts.removeAll(keepingCapacity: true)
        let size = CGFloat(configuration.pointSize)
        let fonts: [CTFont]
        let baseIndex: Int
        if let mix = configuration.mix, !mix.fonts.isEmpty {
            var cache: [FaceRenderRequest: RenderedFont] = [:]
            fonts = mix.fonts.map { font in
                let request = FaceRenderRequest(face: font.face, pointSize: size * font.scale, weight: font.weight)
                do {
                    let rendered = try cache[request] ?? renderer.font(for: request)
                    cache[request] = rendered
                    displayedFonts.append(rendered)
                    return rendered.ctFont
                } catch {
                    return missingFont(size: size * font.scale, path: font.face.path, error: error)
                }
            }
            baseIndex = min(max(0, mix.baseIndex), fonts.count - 1)
        } else if case .built(let built, _) = configuration.mode {
            do {
                let rendered = try renderer.builtFont(at: built.url, pointSize: size)
                displayedFonts.append(rendered)
                fonts = [rendered.ctFont]
            } catch {
                fonts = [missingFont(size: size, path: built.url.path, error: error)]
            }
            baseIndex = 0
        } else {
            fonts = [NSFont.systemFont(ofSize: size) as CTFont]; baseIndex = 0
        }
        let paragraph = NSMutableParagraphStyle(); paragraph.baseWritingDirection = .natural;
        paragraph.alignment = .natural
        if configuration.mode != .empty {
            let font = fonts[baseIndex],
                height = CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)
            paragraph.minimumLineHeight = height; paragraph.maximumLineHeight = height
        }
        attributes = fonts.enumerated().map { index, font in
            let colour: NSColor
            if configuration.mode == .empty {
                colour = MixPalette.placeholderText
            } else if configuration.mix != nil && configuration.colourByFont {
                colour = MixPalette.colour(forMaterialAt: index)
            } else {
                colour = .textColor
            }
            var result: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: colour, .paragraphStyle: paragraph,
            ]
            if let mix = configuration.mix, mix.fonts.indices.contains(index) {
                let material = mix.fonts[index],
                    delta = (material.weight ?? material.face.weightClass) - material.face.weightClass
                if !material.face.axes.contains(where: { $0.tag == "wght" }), delta >= 50 {
                    let d = Double(min(delta, 500))
                    result[.strokeWidth] = -(d * 0.02); result[.strokeColor] = colour
                    result[.kern] = d / 1000 * 0.2 * CTFontGetSize(font)
                }
                if configuration.colourByFont {
                    // A thin pattern per font (WCAG 1.4.1). Missing runs never get one: they keep `missing` below.
                    let token = MixPalette.attributionToken(forMaterialAt: index)
                    result[.underlineStyle] = token.underlineStyle.rawValue
                    result[.underlineColor] = colour
                    result[.toolTip] = PreviewText.runToolTip(token: token, face: material.face)
                }
            }
            return result
        }
        // The missing fill is a low-contrast tint, so missing runs also get a high-contrast shape cue (ui-shell.md
        // §S9). The underline is thick so it never reads as a thin dashed underline used to mark something else.
        // Restyles, edits and the size-only and colour-only reapply paths all read this one dictionary.
        missing = [
            .font: fonts[0], .foregroundColor: NSColor.textColor, .backgroundColor: MixPalette.missingBackground,
            .underlineStyle: NSUnderlineStyle([.thick, .patternDash]).rawValue,
            .underlineColor: MixPalette.missingUnderline, .paragraphStyle: paragraph,
        ]
        if configuration.mix != nil && configuration.colourByFont {
            missing[.toolTip] = PreviewText.missingRunToolTip
        }
        textView?.typingAttributes = attributes[0]
    }
    private func missingFont(size: CGFloat, path: String, error: any Error) -> CTFont {
        if failedPaths.insert(path).inserted {
            AppLog.app.error(
                "Couldn't preview font at \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        // A vanished material stays a LastResort box; borrowing a different font would misrepresent the result.
        return CTFontCreateWithFontDescriptor(LastResort.shared.descriptor, size, nil)
    }
    private func restyleAll() {
        guard let view = textView, let storage = view.textStorage else { return }
        restyle(NSRange(location: 0, length: storage.length))
        view.typingAttributes = attributes[0]
    }
    private func restyle(_ range: NSRange, delta: Int? = nil) {
        guard let view = textView, let storage = view.textStorage, !isRestyling else { return }
        isRestyling = true
        defer { isRestyling = false }
        if recordsHistory { restyledRanges.append(range) }
        let undo = view.undoManager
        let registration = undo?.isUndoRegistrationEnabled == true
        if registration { undo?.disableUndoRegistration() }
        defer { if registration { undo?.enableUndoRegistration() } }
        storage.beginEditing()
        let string = storage.string as NSString
        var newParagraphs: [ParagraphRuns] = []
        var start = range.location
        while start < NSMaxRange(range) {
            let paragraphRange = string.paragraphRange(for: NSRange(location: start, length: 0))
            let text = string.substring(with: paragraphRange)
            let runs = PreviewRuns.runs(text[...], source: source)
            runComputeCount += 1
            for run in runs {
                let attrs = run.source.flatMap { attributes.indices.contains($0) ? attributes[$0] : nil } ?? missing
                storage.setAttributes(
                    attrs, range: NSRange(location: start + run.range.location, length: run.range.length))
            }
            newParagraphs.append(ParagraphRuns(length: paragraphRange.length, runs: runs))
            start = NSMaxRange(paragraphRange)
        }
        storage.endEditing()
        view.typingAttributes = attributes[0]
        if let delta {
            updateCachedParagraphs(restyled: range, delta: delta, in: string, with: newParagraphs)
        } else {
            cachedParagraphs = newParagraphs
            cachedLength = storage.length
        }
    }
    private func reapplyAttributes() {
        guard let view = textView, let storage = view.textStorage, !isRestyling else { return }
        guard let paragraphs = cachedParagraphs, cachedLength == storage.length else {
            restyleAll()
            return
        }
        isRestyling = true
        defer { isRestyling = false }
        if recordsHistory { restyledRanges.append(NSRange(location: 0, length: storage.length)) }
        let undo = view.undoManager
        let registration = undo?.isUndoRegistrationEnabled == true
        if registration { undo?.disableUndoRegistration() }
        defer { if registration { undo?.enableUndoRegistration() } }
        storage.beginEditing()
        var offset = 0
        for paragraph in paragraphs {
            for run in paragraph.runs {
                let attrs = run.source.flatMap { attributes.indices.contains($0) ? attributes[$0] : nil } ?? missing
                storage.setAttributes(
                    attrs, range: NSRange(location: offset + run.range.location, length: run.range.length))
            }
            offset += paragraph.length
        }
        storage.endEditing()
        view.typingAttributes = attributes[0]
    }
    private func updateDisplayAttributes() {
        guard let mix = configuration.mix else { return }
        for index in attributes.indices {
            let colour: NSColor = configuration.colourByFont ? MixPalette.colour(forMaterialAt: index) : .textColor
            attributes[index][.foregroundColor] = colour
            if attributes[index][.strokeWidth] != nil {
                attributes[index][.strokeColor] = colour
            }
            if configuration.colourByFont, mix.fonts.indices.contains(index) {
                let token = MixPalette.attributionToken(forMaterialAt: index)
                attributes[index][.underlineStyle] = token.underlineStyle.rawValue
                attributes[index][.underlineColor] = colour
                attributes[index][.toolTip] = PreviewText.runToolTip(token: token, face: mix.fonts[index].face)
            } else {
                attributes[index].removeValue(forKey: .underlineStyle)
                attributes[index].removeValue(forKey: .underlineColor)
                attributes[index].removeValue(forKey: .toolTip)
            }
        }
        if configuration.colourByFont {
            missing[.toolTip] = PreviewText.missingRunToolTip
        } else {
            missing.removeValue(forKey: .toolTip)
        }
        textView?.typingAttributes = attributes[0]
    }
    private func reapplyDisplayAttributes() {
        guard let view = textView, let storage = view.textStorage, !isRestyling else { return }
        guard let paragraphs = cachedParagraphs, cachedLength == storage.length else {
            restyleAll()
            return
        }
        isRestyling = true
        defer { isRestyling = false }
        if recordsHistory { restyledRanges.append(NSRange(location: 0, length: storage.length)) }
        let undo = view.undoManager
        let registration = undo?.isUndoRegistrationEnabled == true
        if registration { undo?.disableUndoRegistration() }
        defer { if registration { undo?.enableUndoRegistration() } }
        let displayUpdates: [[NSAttributedString.Key: Any]] = attributes.indices.map { index in
            var update: [NSAttributedString.Key: Any] = [:]
            if let foreground = attributes[index][.foregroundColor] { update[.foregroundColor] = foreground }
            if let stroke = attributes[index][.strokeColor] { update[.strokeColor] = stroke }
            if let style = attributes[index][.underlineStyle] { update[.underlineStyle] = style }
            if let underline = attributes[index][.underlineColor] { update[.underlineColor] = underline }
            if let toolTip = attributes[index][.toolTip] { update[.toolTip] = toolTip }
            return update
        }
        storage.beginEditing()
        var offset = 0
        for paragraph in paragraphs {
            for run in paragraph.runs {
                let runRange = NSRange(location: offset + run.range.location, length: run.range.length)
                if let source = run.source, displayUpdates.indices.contains(source) {
                    storage.addAttributes(displayUpdates[source], range: runRange)
                    if !configuration.colourByFont {
                        storage.removeAttribute(.underlineStyle, range: runRange)
                        storage.removeAttribute(.underlineColor, range: runRange)
                        storage.removeAttribute(.toolTip, range: runRange)
                    }
                } else if configuration.colourByFont {
                    storage.addAttributes([.toolTip: PreviewText.missingRunToolTip], range: runRange)
                } else {
                    storage.removeAttribute(.toolTip, range: runRange)
                }
            }
            offset += paragraph.length
        }
        storage.endEditing()
        view.typingAttributes = attributes[0]
    }
    /// Keeps the cached runs equal to what a full restyle would compute after an edit that changed the length by
    /// `delta` and restyled the paragraphs in `range` (current coordinates). Text outside `range` is unchanged.
    /// When the cache can't follow the edit it is dropped, and the next size or colour change restyles everything.
    private func updateCachedParagraphs(
        restyled range: NSRange, delta: Int, in string: NSString, with restyledRuns: [ParagraphRuns]
    ) {
        guard var paragraphs = cachedParagraphs, cachedLength + delta == string.length else {
            cachedParagraphs = nil
            return
        }
        // Release the stored reference so the splice below mutates the buffer instead of copying every paragraph.
        cachedParagraphs = nil
        let oldStart = range.location
        let oldEnd = NSMaxRange(range) - delta
        var index = 0
        var offset = 0
        while index < paragraphs.count, offset < oldStart {
            offset += paragraphs[index].length
            index += 1
        }
        // A CR LF pair split or joined at the edit moves a paragraph start; that is rare, so just drop the cache.
        guard offset == oldStart else { return }
        let first = index
        while index < paragraphs.count, offset < oldEnd {
            offset += paragraphs[index].length
            index += 1
        }
        guard offset == oldEnd else { return }
        paragraphs.replaceSubrange(first..<index, with: restyledRuns)
        cachedParagraphs = paragraphs
        cachedLength = string.length
    }
}
