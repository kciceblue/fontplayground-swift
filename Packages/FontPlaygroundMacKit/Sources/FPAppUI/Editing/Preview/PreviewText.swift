import FPCore
import Foundation

public struct MissingNote: Equatable {
    public var text: String; public var buttonTitle: String; public var request: PickRequest
}
public enum PreviewText {
    public static var title: String { String(localized: "Preview", bundle: .module, comment: "preview.title") }
    public static var hint: String {
        String(localized: "Click and type to try your own text", bundle: .module, comment: "preview.hint")
    }
    public static var colourByFont: String {
        String(localized: "Colour by Font", bundle: .module, comment: "preview.colourByFont")
    }
    public static var colourHelp: String {
        String(
            localized: "Draw each font's characters in that font's colour", bundle: .module,
            comment: "preview.colourHelp")
    }
    public static var size: String { String(localized: "Size", bundle: .module, comment: "preview.size") }
    public static var sampleText: String {
        String(localized: "Sample Text", bundle: .module, comment: "preview.sampleText")
    }
    @TaskLocal static var samplePresetScanObserver: (@Sendable () -> Void)?
    private static let maxSamplePresetUTF8Count =
        Samples.presets.map { max($0.text.utf8.count, $0.text.decomposedStringWithCanonicalMapping.utf8.count) }.max()
        ?? 0
    private static var customText: String {
        String(localized: "Custom Text", bundle: .module, comment: "preview.customText")
    }
    public static func sampleSelectionLabel(_ text: String) -> String {
        // Derive the selection from the recipe so typing, undo and document loads stay in sync.
        let bytes = text.utf8
        let limit = maxSamplePresetUTF8Count + 1
        if bytes.index(bytes.startIndex, offsetBy: limit, limitedBy: bytes.endIndex) != nil { return customText }
        Self.samplePresetScanObserver?()
        guard let preset = Samples.presets.first(where: { $0.text.utf8.elementsEqual(text.utf8) }) else {
            return customText
        }
        return ModelText.samplePresetLabel(preset.id)
    }
    /// WCAG 2.5.3 (Label in Name): Voice Control users say the visible title, so it is an input label too. The
    /// accessibility label stays "Sample Text" and the title stays its value (AC-504-M6).
    public static func sampleInputLabels(_ selectionLabel: String) -> [String] { [selectionLabel, sampleText] }
    public static var sampleHelp: String {
        String(
            localized: "Replace the text with a sample (⌘Z brings yours back)", bundle: .module,
            comment: "preview.sampleHelp")
    }
    public static var placeholder: String {
        String(localized: "Type something to see it in your font", bundle: .module, comment: "preview.placeholder")
    }
    public static var builtBadge: String {
        String(localized: "Built font", bundle: .module, comment: "preview.builtBadge")
    }
    public static var findFont: String {
        String(localized: "Find a font…", bundle: .module, comment: "preview.findFont")
    }
    public static var sizeAccessibilityLabel: String {
        String(localized: "Preview size", bundle: .module, comment: "preview.sizeAccessibilityLabel")
    }
    public static var builtBadgeAccessibilityLabel: String {
        String(localized: "Showing the built font", bundle: .module, comment: "preview.builtBadgeAccessibilityLabel")
    }
    public static var editorAccessibilityLabel: String {
        String(localized: "Preview text", bundle: .module, comment: "preview.editorAccessibilityLabel")
    }
    public static var editorHelp: String {
        String(
            localized: "Type to try your own text. Each character is drawn by the font that will draw it in your font.",
            bundle: .module, comment: "preview.editorHelp")
    }
    public static func sizeText(_ size: Int) -> String {
        String(localized: "\(size) pt", bundle: .module, comment: "preview.sizeValue")
    }
    public static func sizeAccessibilityValue(_ size: Int) -> String {
        String(localized: "\(size) points", bundle: .module, comment: "preview.sizeAccessibilityValue")
    }
    public static func builtHelp(_ displayName: String) -> String {
        String(
            localized:
                "Showing \(displayName), the font that was just built. Change your font to go back to the preview of the mix.",
            bundle: .module, comment: "preview.builtHelp")
    }
    public static func addFontButtonTitle(_ language: Language) -> String {
        let label = ModelText.languageShortLabel(language.id)
        return String(localized: "Add a font for \(label)…", bundle: .module, comment: "preview.addFont")
    }
    public static func missingText(_ scalars: [Unicode.Scalar]) -> String {
        var listed = scalars.prefix(12).map { "“\($0)”" }.joined(separator: ModelText.listSeparator)
        if scalars.count > 12 {
            let remainder = scalars.count - 12;
            listed = String(
                localized: "\(listed) and \(remainder) more", bundle: .module, comment: "preview.moreMissing")
        }
        if scalars.count == 1 {
            return String(
                localized: "\(listed) isn't in any of your fonts, so it would show as a box.", bundle: .module,
                comment: "preview.missingOne")
        }
        return String(
            localized: "\(listed) aren't in any of your fonts, so they would show as boxes.", bundle: .module,
            comment: "preview.missingMany")
    }
    public static func runToolTip(
        token: MixAttributionToken, face: FaceRecord, locale: Locale = .current
    ) -> String {
        let number = token.badgeNumber.formatted(.number.locale(locale))
        return String(localized: "#\(number) \(face.displayName)", bundle: .module, comment: "preview.run.toolTip")
    }
    public static var missingRunToolTip: String {
        String(
            localized: "Missing character — no font in your recipe covers it", bundle: .module,
            comment: "preview.run.missingToolTip")
    }
    public static func caretAttributionText(
        _ attribution: PreviewCaretAttribution, draws: String? = nil, locale: Locale = .current
    ) -> String {
        switch attribution {
        case .attributed(let token, let family, let style):
            let number = token.badgeNumber.formatted(.number.locale(locale))
            let fontName = style.isEmpty ? family : "\(family) \(style)"
            if let draws, !draws.isEmpty {
                return String(
                    localized: "Cursor at #\(number) \(fontName) — \(draws)", bundle: .module,
                    comment: "preview.caret.attributedWithDraws")
            }
            return String(
                localized: "Cursor at #\(number) \(fontName)", bundle: .module, comment: "preview.caret.attributed")
        case .missing(let character):
            return String(
                localized: "Missing character “\(character)” — no font in your recipe covers it", bundle: .module,
                comment: "preview.caret.missing")
        }
    }
    /// `showsPattern` is false while Colour by Font is off: no underline is drawn then, so none is described.
    public static func runAccessibilityLabel(
        _ attribution: PreviewCaretAttribution, showsPattern: Bool = true, locale: Locale = .current
    ) -> String {
        switch attribution {
        case .attributed(let token, let family, let style):
            let number = token.badgeNumber.formatted(.number.locale(locale))
            let fontName = style.isEmpty ? family : "\(family) \(style)"
            guard showsPattern else {
                return String(
                    localized: "Font #\(number), \(fontName)", bundle: .module,
                    comment: "preview.run.accessibilityPlain")
            }
            let pattern = token.pattern.localizedName
            return String(
                localized: "Font #\(number), \(fontName), \(pattern)", bundle: .module,
                comment: "preview.run.accessibility")
        case .missing(let character):
            return String(
                localized: "Missing character “\(character)”, not covered by any font", bundle: .module,
                comment: "preview.run.missingAccessibility")
        }
    }
    public static func missingNote(for missing: [Unicode.Scalar]) -> MissingNote? {
        guard !missing.isEmpty else { return nil }
        let language = Languages.languagesForMissing(missing).first
        return MissingNote(
            text: missingText(missing), buttonTitle: language.map(addFontButtonTitle) ?? findFont,
            request: PickRequest(languageID: language?.id.rawValue ?? "any"))
    }
    public static func missingNote(_ configuration: PreviewConfiguration, text: String) -> MissingNote? {
        missingNote(for: configuration.missingScalars(in: text))
    }
}
