import FPCore
import Foundation

public enum PreviewRuns {
    public static func sources(_ paragraph: Substring.UnicodeScalarView, source: (Unicode.Scalar) -> Int?) -> [Int?] {
        var result: [Int?] = [], before: Int?
        for scalar in paragraph {
            if TextUtil.isIgnorable(scalar) {
                if before == nil { before = paragraph.first(where: { !TextUtil.isIgnorable($0) }).flatMap(source) ?? 0 }
                result.append(before)
            } else {
                let current = source(scalar); result.append(current); before = current ?? 0
            }
        }
        return result
    }
    public static func runs(_ paragraph: Substring, source: (Unicode.Scalar) -> Int?) -> [(
        range: NSRange, source: Int?
    )] {
        let indices = sources(paragraph.unicodeScalars, source: source)
        var result: [(range: NSRange, source: Int?)] = [], position = 0
        for (scalar, index) in zip(paragraph.unicodeScalars, indices) {
            let length = scalar.value > 0xFFFF ? 2 : 1
            if let previous = result.last, previous.source == index {
                result[result.count - 1].range.length += length
            } else {
                result.append((NSRange(location: position, length: length), index))
            }
            position += length
        }
        return result
    }
}

/// Active font attribution at the text caret (or a missing-character notice when uncovered).
public enum PreviewCaretAttribution: Equatable, Sendable {
    case attributed(token: MixAttributionToken, family: String, style: String)
    case missing(character: String)

    /// Same font for VoiceOver: every uncovered character is one "missing" run, whichever character it is.
    func announcesSameRun(as other: PreviewCaretAttribution?) -> Bool {
        switch (self, other) {
        case (.missing, .missing?): true
        default: self == other
        }
    }
}

public enum PreviewAttribution {
    /// Resolves the font attribution at `selectedRange` in O(1) for visible characters, matching `PreviewRuns.sources`.
    public static func caretAttribution(
        in text: String, selectedRange: NSRange, configuration: PreviewConfiguration
    ) -> PreviewCaretAttribution? {
        guard let mix = configuration.mix, !mix.fonts.isEmpty else { return nil }
        let nsText = text as NSString
        let length = nsText.length
        guard length > 0 else { return nil }
        let rawLocation = selectedRange.location == NSNotFound ? 0 : selectedRange.location
        let probeLocation = rawLocation >= length ? length - 1 : max(0, rawLocation)
        guard let probed = scalar(in: nsText, atUTF16Index: probeLocation) else { return nil }
        if !TextUtil.isIgnorable(probed.scalar) {
            if let source = configuration.source(of: probed.scalar), mix.fonts.indices.contains(source) {
                return attributed(source: source, in: mix)
            }
            return .missing(character: String(probed.scalar))
        }
        // Same paragraph bounds as PreviewStyler, so a caret on a line break never borrows the next line's font.
        let paragraph = nsText.paragraphRange(for: NSRange(location: probed.range.location, length: 0))
        if let source = precedingVisibleSource(
            in: nsText, from: probed.range.location, to: paragraph.location, configuration: configuration)
        {
            return attributed(source: source, in: mix)
        }
        if let source = followingVisibleSource(
            in: nsText, from: NSMaxRange(probed.range), to: NSMaxRange(paragraph), configuration: configuration)
        {
            return attributed(source: source, in: mix)
        }
        return attributed(source: 0, in: mix)
    }

    /// Per-run attributions clipped to `range` in UTF-16 coordinates, for programmatic accessibility queries.
    public static func runs(
        in text: String, range: NSRange, configuration: PreviewConfiguration
    ) -> [(range: NSRange, attribution: PreviewCaretAttribution)] {
        guard let mix = configuration.mix, !mix.fonts.isEmpty else { return [] }
        let nsText = text as NSString
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: nsText.length))
        guard clamped.length > 0 else { return [] }
        var result: [(range: NSRange, attribution: PreviewCaretAttribution)] = []
        var start = clamped.location
        while start < NSMaxRange(clamped) {
            let paragraphRange = nsText.paragraphRange(for: NSRange(location: start, length: 0))
            let paragraph = nsText.substring(with: paragraphRange)
            for run in PreviewRuns.runs(paragraph[...], source: configuration.source) {
                let globalRange = NSRange(
                    location: paragraphRange.location + run.range.location, length: run.range.length)
                let clipped = NSIntersectionRange(globalRange, clamped)
                guard clipped.length > 0 else { continue }
                let attribution: PreviewCaretAttribution
                if let source = run.source, mix.fonts.indices.contains(source) {
                    attribution = attributed(source: source, in: mix)
                } else {
                    attribution = .missing(character: nsText.substring(with: clipped))
                }
                result.append((clipped, attribution))
            }
            start = NSMaxRange(paragraphRange)
        }
        return result
    }

    private static func attributed(source: Int, in mix: Mix) -> PreviewCaretAttribution {
        let index = mix.fonts.indices.contains(source) ? source : 0
        let face = mix.fonts[index].face
        return .attributed(
            token: MixPalette.attributionToken(forMaterialAt: index), family: face.family, style: face.style)
    }

    private static func scalar(
        in nsText: NSString, atUTF16Index index: Int
    ) -> (scalar: Unicode.Scalar, range: NSRange)? {
        guard index >= 0 && index < nsText.length else { return nil }
        let unit = nsText.character(at: index)
        if UTF16.isTrailSurrogate(unit), index > 0, UTF16.isLeadSurrogate(nsText.character(at: index - 1)) {
            let range = NSRange(location: index - 1, length: 2)
            guard let value = nsText.substring(with: range).unicodeScalars.first else { return nil }
            return (value, range)
        }
        if UTF16.isLeadSurrogate(unit), index + 1 < nsText.length,
            UTF16.isTrailSurrogate(nsText.character(at: index + 1))
        {
            let range = NSRange(location: index, length: 2)
            guard let value = nsText.substring(with: range).unicodeScalars.first else { return nil }
            return (value, range)
        }
        guard let value = Unicode.Scalar(unit) else { return nil }
        return (value, NSRange(location: index, length: 1))
    }

    private static func precedingVisibleSource(
        in nsText: NSString, from location: Int, to lowerBound: Int, configuration: PreviewConfiguration
    ) -> Int? {
        var cursor = location
        while cursor > lowerBound {
            guard let prev = scalar(in: nsText, atUTF16Index: cursor - 1) else { break }
            if !TextUtil.isIgnorable(prev.scalar) { return configuration.source(of: prev.scalar) ?? 0 }
            cursor = prev.range.location
        }
        return nil
    }

    private static func followingVisibleSource(
        in nsText: NSString, from location: Int, to upperBound: Int, configuration: PreviewConfiguration
    ) -> Int? {
        var cursor = location
        while cursor < upperBound {
            guard let next = scalar(in: nsText, atUTF16Index: cursor) else { break }
            if !TextUtil.isIgnorable(next.scalar) { return configuration.source(of: next.scalar) ?? 0 }
            cursor = NSMaxRange(next.range)
        }
        return nil
    }
}
public enum PreviewZoom {
    public static let range = 10...96
    public static let steps = [10, 12, 14, 18, 24, 30, 36, 48, 64, 72, 96]
    public static let defaultSize = 30
    public static func size(from start: Int, magnification: Double) -> Int {
        min(96, max(10, Int((Double(start) * (1 + magnification)).rounded())))
    }
    public static func scrollSteps(delta: Double, precise: Bool, carry: inout Double) -> Int {
        carry += delta; let unit = precise ? 8.0 : 1.0, steps = Int(carry / unit); carry -= Double(steps) * unit;
        return steps
    }
    public static func next(after size: Int) -> Int { steps.first { $0 > size } ?? 96 }
    public static func previous(before size: Int) -> Int { steps.last { $0 < size } ?? 10 }
}
