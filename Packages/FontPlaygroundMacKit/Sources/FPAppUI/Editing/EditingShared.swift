// Types shared by the editing surfaces. Spec: docs/specs/ui-editing.md §S3. Keep identical to the spec.
import AppKit
import FPCore

/// What the recipe column or the preview's missing-characters note asks of the font picker (ui/requests.py).
public struct PickRequest: Equatable, Sendable {
    /// A `Language` id: what the picker lists, and what an added font is for ("any" for Any language).
    public var languageID: String
    /// The material being replaced (Change…); nil adds a font.
    public var replaceKey: FaceKey?

    public init(languageID: String, replaceKey: FaceKey? = nil) {
        self.languageID = languageID
        self.replaceKey = replaceKey
    }
}

/// The picker's candidate, drawn by the preview instead of the recipe until the picker closes.
public struct PreviewTrial: Equatable {
    public var mix: Mix
    public var banner: String

    public init(mix: Mix, banner: String) {
        self.mix = mix
        self.banner = banner
    }
}

/// A font the build flow just produced. The preview draws it until the recipe no longer matches it.
public struct BuiltFontPreview: Equatable {
    public var url: URL
    /// "Family Style" as written into the font.
    public var displayName: String
    /// What it was built from.
    public var spec: ForgeSpec

    public init(url: URL, displayName: String, spec: ForgeSpec) {
        self.url = url
        self.displayName = displayName
        self.spec = spec
    }

    /// Stale once anything that reaches the build changed (the sample text does not).
    public func isStale(for recipe: Recipe) -> Bool { recipe.forgeSpec() != spec }
}

/// Distinct underline patterns paired with `MixPalette` colours so font attribution never relies on hue alone.
/// All are thin, so none reads as the thick dashed underline that marks a missing character (ui-shell.md §S9).
public enum MixUnderlinePattern: Int, CaseIterable, Equatable, Sendable {
    case single = 0
    case double = 1
    case dotted = 2
    case dashed = 3
    case dashDot = 4

    public var underlineStyle: NSUnderlineStyle {
        switch self {
        case .single: .single
        case .double: .double
        case .dotted: [.single, .patternDot]
        case .dashed: [.single, .patternDash]
        case .dashDot: [.single, .patternDashDot]
        }
    }

    public var localizedName: String {
        switch self {
        case .single:
            String(localized: "solid underline", bundle: .module, comment: "attribution.pattern.single")
        case .double:
            String(localized: "double underline", bundle: .module, comment: "attribution.pattern.double")
        case .dotted:
            String(localized: "dotted underline", bundle: .module, comment: "attribution.pattern.dotted")
        case .dashed:
            String(localized: "dashed underline", bundle: .module, comment: "attribution.pattern.dashed")
        case .dashDot:
            String(localized: "dash-dot underline", bundle: .module, comment: "attribution.pattern.dashDot")
        }
    }
}

/// Shared non-colour + colour attribution token linking a font card to its preview runs.
public struct MixAttributionToken: Equatable, Sendable {
    public let materialIndex: Int
    public var badgeNumber: Int { materialIndex + 1 }
    public let pattern: MixUnderlinePattern

    public init(materialIndex: Int) {
        let normalized = max(0, materialIndex)
        self.materialIndex = normalized
        let patterns = MixUnderlinePattern.allCases
        self.pattern = patterns[normalized % patterns.count]
    }

    public var underlineStyle: NSUnderlineStyle { pattern.underlineStyle }
    @MainActor public var colour: NSColor { MixPalette.colour(forMaterialAt: materialIndex) }
}

/// UI-M4: text colours and boundaries remain legible in every system appearance.
@MainActor public enum MixPalette {
    private static let colours = (0..<4).map { index in
        dynamic(name: "FPMix\(index)") { dark, contrast in
            hex(forMaterialAt: index, dark: dark, increasedContrast: contrast)
        }
    }
    public static func colour(forMaterialAt index: Int) -> NSColor { colours[((index % 4) + 4) % 4] }
    nonisolated public static func attributionToken(forMaterialAt index: Int) -> MixAttributionToken {
        MixAttributionToken(materialIndex: index)
    }
    public static let badgeForeground = dynamic(name: "FPBadgeForeground", value: badgeForegroundHex)
    public static let missingBackground = dynamic(name: "FPMissingBackground", value: missingHex)
    public static let missingUnderline = dynamic(name: "FPMissingUnderline", value: missingUnderlineHex)
    public static let cardStroke = dynamic(name: "FPCardStroke", value: cardStrokeHex)
    public static let warningText = dynamic(name: "FPWarningText", value: warningHex)
    public static let successText = dynamic(name: "FPSuccessText", value: successHex)
    public static let errorText = dynamic(name: "FPErrorText", value: errorHex)
    public static let placeholderText = dynamic(name: "FPPlaceholderText", value: placeholderHex)
    nonisolated public static func hex(forMaterialAt index: Int, dark: Bool, increasedContrast: Bool) -> UInt32 {
        let table: [[UInt32]] = [
            [0x1a6bd8, 0xb85209, 0x267a3a, 0x7c3aed],
            [0x6aa3ff, 0xf5a25d, 0x5cc27a, 0xc79bff],
            [0x0a4ea8, 0x8a3800, 0x1c6630, 0x5b21b6],
            [0xa8c8ff, 0xffc58f, 0x8fe3a8, 0xdcc6ff],
        ]
        return table[column(dark: dark, contrast: increasedContrast)][((index % 4) + 4) % 4]
    }
    nonisolated public static func badgeForegroundHex(dark: Bool, increasedContrast: Bool) -> UInt32 {
        dark ? 0x000000 : 0xffffff
    }
    nonisolated public static func missingHex(dark: Bool, increasedContrast: Bool) -> UInt32 {
        [0xffb3b3, 0x7a2e2e, 0xff8a8a, 0xa32b2b][column(dark: dark, contrast: increasedContrast)]
    }
    nonisolated public static func missingUnderlineHex(dark: Bool, increasedContrast: Bool) -> UInt32 {
        [0xb91c1c, 0xff7a7a, 0x7a0a0a, 0xffc2c2][column(dark: dark, contrast: increasedContrast)]
    }
    nonisolated public static func cardStrokeHex(dark: Bool, increasedContrast: Bool) -> UInt32 {
        [0xc6c6c8, 0x3a3a3c, 0x6e6e73, 0x98989d][column(dark: dark, contrast: increasedContrast)]
    }
    nonisolated public static func warningHex(dark: Bool, increasedContrast: Bool) -> UInt32 {
        [0xa64800, 0xf5a25d, 0x7d3200, 0xffc58f][column(dark: dark, contrast: increasedContrast)]
    }
    nonisolated public static func successHex(dark: Bool, increasedContrast: Bool) -> UInt32 {
        [0x1f6d32, 0x5cc27a, 0x165928, 0x8fe3a8][column(dark: dark, contrast: increasedContrast)]
    }
    nonisolated public static func errorHex(dark: Bool, increasedContrast: Bool) -> UInt32 {
        [0xc41e1c, 0xff6b63, 0x990f0d, 0xff9e99][column(dark: dark, contrast: increasedContrast)]
    }
    nonisolated public static func placeholderHex(dark: Bool, increasedContrast: Bool) -> UInt32 {
        [0x666666, 0x9e9e9e, 0x4d4d4d, 0xc2c2c2][column(dark: dark, contrast: increasedContrast)]
    }
    nonisolated private static func column(dark: Bool, contrast: Bool) -> Int { (dark ? 1 : 0) + (contrast ? 2 : 0) }
    // Accessibility names are bestMatch results, not constructible NSAppearance instances.
    nonisolated static func appearanceTraits(for match: NSAppearance.Name?) -> (dark: Bool, increasedContrast: Bool) {
        (
            match == .darkAqua || match == .accessibilityHighContrastDarkAqua,
            match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
        )
    }
    private static func dynamic(name: String, value: @escaping @Sendable (Bool, Bool) -> UInt32) -> NSColor {
        NSColor(name: NSColor.Name(name)) { appearance in
            let traits = appearanceTraits(
                for: appearance.bestMatch(from: [
                    .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
                ]))
            let hex = value(traits.dark, traits.increasedContrast)
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
    }
}
