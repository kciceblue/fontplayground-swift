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
    private(set) var configuration: PreviewConfiguration
    private let recordsHistory: Bool
    private var isRestyling = false
    private var sources: [UInt32: Int] = [:]
    private var cachedFonts: [CTFont] = []
    private var cachedBaseIndex = 0
    private var attributes: [[NSAttributedString.Key: Any]] = []
    private var missing: [NSAttributedString.Key: Any] = [:]
    private var cachedParagraphs: [ParagraphRuns]?
    private var cachedLength = 0
    private var failedPaths = Set<String>()
    private(set) var restyledRanges: [NSRange] = []
    private(set) var fontRebuildCount = 0
    private(set) var fontRescaleCount = 0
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
        rebuildFonts()
        textView.textStorage?.delegate = self
        restyleAll()
    }
    func resetRestyleLog() { restyledRanges = [] }
    func apply(_ configuration: PreviewConfiguration) {
        let previous = self.configuration
        guard previous != configuration else { return }
        let interval = signposter.beginInterval("PreviewModeChange")
        defer { signposter.endInterval("PreviewModeChange", interval) }
        self.configuration = configuration
        if previous.mode != configuration.mode {
            sources = [:]
            sourceCacheClearCount += 1
            cachedParagraphs = nil
            cachedLength = 0
            rebuildFonts()
            restyleAll()
            return
        }
        if previous.pointSize != configuration.pointSize {
            rescaleFonts()
            rebuildAttributes()
            reapplyAttributes()
            return
        }
        if previous.colourByFont != configuration.colourByFont {
            guard configuration.mix != nil else { return }
            rebuildAttributes()
            reapplyAttributes()
        }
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
            let clamped = NSIntersectionRange(editedRange, NSRange(location: 0, length: textStorage.length))
            let range = (textStorage.string as NSString).paragraphRange(for: clamped)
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
        let size = CGFloat(configuration.pointSize)
        if let mix = configuration.mix, !mix.fonts.isEmpty {
            var cache: [FaceRenderRequest: CTFont] = [:]
            cachedFonts = mix.fonts.map { font in
                let request = FaceRenderRequest(face: font.face, pointSize: size * font.scale, weight: font.weight)
                if let cached = cache[request] { return cached }
                let rendered: CTFont
                do { rendered = try renderer.font(for: request).ctFont } catch {
                    rendered = missingFont(size: size * font.scale, path: font.face.path, error: error)
                }
                cache[request] = rendered
                return rendered
            }
            cachedBaseIndex = min(max(0, mix.baseIndex), cachedFonts.count - 1)
        } else if case .built(let built, _) = configuration.mode {
            do { cachedFonts = [try renderer.builtFont(at: built.url, pointSize: size).ctFont] } catch {
                cachedFonts = [missingFont(size: size, path: built.url.path, error: error)]
            }
            cachedBaseIndex = 0
        } else {
            cachedFonts = [NSFont.systemFont(ofSize: size) as CTFont]
            cachedBaseIndex = 0
        }
        rebuildAttributes()
    }
    private func rescaleFonts() {
        fontRescaleCount += 1
        let size = CGFloat(configuration.pointSize)
        if let mix = configuration.mix, !mix.fonts.isEmpty, cachedFonts.count == mix.fonts.count {
            cachedFonts = zip(mix.fonts, cachedFonts).map { material, font in
                CTFontCreateCopyWithAttributes(font, FontRenderer.quantized(size * material.scale), nil, nil)
            }
        } else if case .built = configuration.mode, let font = cachedFonts.first {
            cachedFonts = [CTFontCreateCopyWithAttributes(font, FontRenderer.quantized(size), nil, nil)]
        } else {
            cachedFonts = [NSFont.systemFont(ofSize: size) as CTFont]
        }
    }
    private func rebuildAttributes() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.baseWritingDirection = .natural
        paragraph.alignment = .natural
        if configuration.mode != .empty {
            let font = cachedFonts[cachedBaseIndex]
            let height = CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)
            paragraph.minimumLineHeight = height
            paragraph.maximumLineHeight = height
        }
        attributes = cachedFonts.enumerated().map { index, font in
            let colour: NSColor
            if configuration.mode == .empty {
                colour = .tertiaryLabelColor
            } else if configuration.mix != nil && configuration.colourByFont {
                colour = MixPalette.colour(forMaterialAt: index)
            } else {
                colour = .textColor
            }
            var result: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: colour, .paragraphStyle: paragraph,
            ]
            if let mix = configuration.mix, mix.fonts.indices.contains(index) {
                let material = mix.fonts[index]
                let delta = (material.weight ?? material.face.weightClass) - material.face.weightClass
                if !material.face.axes.contains(where: { $0.tag == "wght" }), delta >= 50 {
                    let d = Double(min(delta, 500))
                    result[.strokeWidth] = -(d * 0.02)
                    result[.strokeColor] = colour
                    result[.kern] = d / 1000 * 0.2 * CTFontGetSize(font)
                }
            }
            return result
        }
        missing = [
            .font: cachedFonts[0], .foregroundColor: NSColor.textColor,
            .backgroundColor: MixPalette.missingBackground, .paragraphStyle: paragraph,
        ]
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
            updateCachedParagraphs(forNewRange: range, delta: delta, totalLength: storage.length, with: newParagraphs)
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
    private func updateCachedParagraphs(
        forNewRange range: NSRange, delta: Int, totalLength: Int, with replacement: [ParagraphRuns]
    ) {
        let replacementLength = replacement.reduce(0) { $0 + $1.length }
        guard var paragraphs = cachedParagraphs, cachedLength + delta == totalLength,
            replacementLength == range.length
        else {
            cachedParagraphs = nil
            cachedLength = 0
            return
        }
        let oldStart = range.location
        let oldEnd = NSMaxRange(range) - delta
        guard oldStart >= 0, oldEnd >= oldStart, oldEnd <= cachedLength else {
            cachedParagraphs = nil
            cachedLength = 0
            return
        }
        var offset = 0
        var firstIndex: Int?
        var endIndex: Int?
        for index in paragraphs.indices {
            if offset == oldStart, firstIndex == nil { firstIndex = index }
            if offset == oldEnd {
                endIndex = index
                break
            }
            offset += paragraphs[index].length
        }
        if offset == oldStart, firstIndex == nil { firstIndex = paragraphs.count }
        if offset == oldEnd, endIndex == nil { endIndex = paragraphs.count }
        guard let first = firstIndex, let end = endIndex, first <= end else {
            cachedParagraphs = nil
            cachedLength = 0
            return
        }
        paragraphs.replaceSubrange(first..<end, with: replacement)
        cachedParagraphs = paragraphs
        cachedLength = totalLength
    }
}
