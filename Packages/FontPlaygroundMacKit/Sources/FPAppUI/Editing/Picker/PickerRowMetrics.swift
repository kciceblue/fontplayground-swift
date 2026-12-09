import CoreGraphics
import CoreText

struct PickerRowMetrics: Equatable, Sendable {
    static let defaultScale: CGFloat = 1.0
    static let minScale: CGFloat = 1.0
    static let maxScale: CGFloat = 2.0

    static let baseHeaderSize: CGFloat = 13
    static let baseNameSize: CGFloat = 14
    static let baseSecondarySize: CGFloat = 11
    static let baseSampleSize: CGFloat = 18
    static let baseSearchSize: CGFloat = 13

    static let standard = PickerRowMetrics(scale: defaultScale)

    let scale: CGFloat
    let headerSize: CGFloat
    let nameSize: CGFloat
    let secondarySize: CGFloat
    let sampleSize: CGFloat
    let searchFontSize: CGFloat

    let headerRowHeight: CGFloat
    let headerBaseline: CGFloat
    let familyRowHeight: CGFloat
    let nameBaselineFromTop: CGFloat
    let sampleBaselineFromTop: CGFloat

    var activeFontSizes: Set<CGFloat> { [sampleSize, nameSize, secondarySize] }
    var prefetchSizes: [CGFloat] { [sampleSize, nameSize, secondarySize] }

    static func quantized(_ size: CGFloat) -> CGFloat {
        (size * 64).rounded() / 64
    }

    init(scale: CGFloat = defaultScale) {
        let clamped = scale.isFinite ? min(max(scale, Self.minScale), Self.maxScale) : Self.defaultScale
        self.scale = clamped

        let headerSize = Self.quantized(Self.baseHeaderSize * clamped)
        let nameSize = Self.quantized(Self.baseNameSize * clamped)
        let secondarySize = Self.quantized(Self.baseSecondarySize * clamped)
        let sampleSize = Self.quantized(Self.baseSampleSize * clamped)
        let searchFontSize = Self.quantized(Self.baseSearchSize * clamped)

        self.headerSize = headerSize
        self.nameSize = nameSize
        self.secondarySize = secondarySize
        self.sampleSize = sampleSize
        self.searchFontSize = searchFontSize

        let headerFont = Self.systemFont(headerSize)
        let nameFont = Self.systemFont(nameSize)
        let secondaryFont = Self.systemFont(secondarySize)
        let sampleFont = Self.systemFont(sampleSize)

        let headerAscent = CTFontGetAscent(headerFont)
        let headerDescent = CTFontGetDescent(headerFont)
        let headerLeading = max(0, CTFontGetLeading(headerFont))
        let headerTopPadding = ceil(8 * clamped)
        let headerBottomPadding = ceil(4 * clamped)
        let headerBaseline = ceil(headerDescent + headerBottomPadding)
        self.headerBaseline = headerBaseline
        self.headerRowHeight = ceil(headerBaseline + headerAscent + headerLeading + headerTopPadding)

        let topLineAscent = max(CTFontGetAscent(nameFont), CTFontGetAscent(secondaryFont))
        let topLineDescent = max(CTFontGetDescent(nameFont), CTFontGetDescent(secondaryFont))
        let topLineLeading = max(0, max(CTFontGetLeading(nameFont), CTFontGetLeading(secondaryFont)))

        let sampleAscent = CTFontGetAscent(sampleFont)
        let sampleDescent = CTFontGetDescent(sampleFont)
        let sampleLeading = max(0, CTFontGetLeading(sampleFont))

        let topPadding = ceil(6 * clamped)
        let lineSpacing = ceil(max(8 * clamped, topLineLeading + sampleLeading))
        let bottomPadding = ceil(10 * clamped)

        let nameBaselineFromTop = ceil(topPadding + topLineAscent)
        let sampleBaselineFromTop = ceil(nameBaselineFromTop + topLineDescent + lineSpacing + sampleAscent)
        self.nameBaselineFromTop = nameBaselineFromTop
        self.sampleBaselineFromTop = sampleBaselineFromTop
        self.familyRowHeight = ceil(sampleBaselineFromTop + sampleDescent + sampleLeading + bottomPadding)
    }

    private static func systemFont(_ size: CGFloat) -> CTFont {
        CTFontCreateUIFontForLanguage(.system, size, nil)!
    }
}
