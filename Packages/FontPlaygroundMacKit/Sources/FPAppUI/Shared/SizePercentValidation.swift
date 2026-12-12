import Foundation

/// What `PercentStepperField` accepts: a whole size from 10 % to 1000 %. Anything else is refused with a reason
/// instead of being clamped or reverted without a word (AGENTS.md rule 7).
enum SizePercentValidation: Sendable {
    static let minimum = 10
    static let maximum = 1000
    static let range: ClosedRange<Int> = minimum...maximum

    enum Failure: Error, Equatable, Sendable {
        case empty
        case nonNumeric
        case belowMinimum
        case aboveMaximum

        var message: String {
            switch self {
            case .empty: SizePercentText.emptyError
            case .nonNumeric: SizePercentText.nonNumericError
            case .belowMinimum: SizePercentText.belowMinimumError
            case .aboveMaximum: SizePercentText.aboveMaximumError
            }
        }
    }

    static func parse(_ text: String, locale: Locale = .autoupdatingCurrent) -> Result<Int, Failure> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        if let value = Int(trimmed) { return check(Decimal(value)) }
        if let value = localizedWholeNumber(trimmed, locale: locale) { return check(value) }
        // ASCII digits too long for Int (and for the formatter) are still a number, just far out of range.
        let digits = trimmed.first == "-" || trimmed.first == "+" ? trimmed.dropFirst() : trimmed[...]
        if !digits.isEmpty && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber) {
            return trimmed.first == "-" ? .failure(.belowMinimum) : .failure(.aboveMaximum)
        }
        return .failure(.nonNumeric)
    }

    private static func check(_ value: Decimal) -> Result<Int, Failure> {
        if value < Decimal(minimum) { return .failure(.belowMinimum) }
        if value > Decimal(maximum) { return .failure(.aboveMaximum) }
        return .success(NSDecimalNumber(decimal: value).intValue)
    }

    /// The field used to be `TextField(value:format: .number)`, which took locale-grouped whole numbers
    /// ("1,000" in English, "1.000" in German) and other digit systems. A non-lenient formatter keeps those
    /// without the format style's prefix parsing ("12.5" → 12, "100abc" → 100).
    private static func localizedWholeNumber(_ text: String, locale: Locale) -> Decimal? {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.isLenient = false
        formatter.allowsFloats = false
        formatter.generatesDecimalNumbers = true
        return formatter.number(from: text)?.decimalValue
    }
}

enum SizePercentText {
    static let percentSuffix = String(localized: "%", bundle: .module, comment: "sizePercent.suffix")
    // Interpolated, so the catalog key spells "%%": a plain "10% to" reads as a "% to" format specifier (F7).
    // Strings, not Ints, so 1000 isn't grouped as "1,000": the field shows and takes the plain number.
    static let minimum = String(SizePercentValidation.minimum)
    static let maximum = String(SizePercentValidation.maximum)
    static let rangeInstruction = String(
        localized: "\(SizePercentText.minimum)% to \(SizePercentText.maximum)%", bundle: .module,
        comment: "sizePercent.range")
    static let rangeAccessibilityHint = String(
        localized: "Allowed range: \(SizePercentText.minimum)% to \(SizePercentText.maximum)%.",
        bundle: .module, comment: "sizePercent.range.hint")
    static let emptyError = String(
        localized: "Type a size from \(SizePercentText.minimum)% to \(SizePercentText.maximum)%.",
        bundle: .module, comment: "sizePercent.error.empty")
    static let nonNumericError = String(
        localized: "Use a whole number from \(SizePercentText.minimum)% to \(SizePercentText.maximum)%.",
        bundle: .module, comment: "sizePercent.error.nonNumeric")
    static let belowMinimumError = String(
        localized: "Size must be at least 10%.", bundle: .module, comment: "sizePercent.error.belowMinimum")
    static let aboveMaximumError = String(
        localized: "Size must be at most 1000%.", bundle: .module, comment: "sizePercent.error.aboveMaximum")
}

/// The text `PercentStepperField` is editing, kept apart from the view so the commit rules are testable.
struct PercentStepperFieldState: Equatable, Sendable {
    var committed: Int
    var draft: String
    var error: SizePercentValidation.Failure?

    init(committed: Int) {
        self.committed = committed
        self.draft = String(committed)
        self.error = nil
    }

    /// A valid draft becomes the committed value. An invalid one stays as typed with its error; the announcement
    /// is returned only when the error is new, so VoiceOver isn't told the same thing on every focus change.
    mutating func commit(locale: Locale = .autoupdatingCurrent) -> (committedValue: Int?, announcement: String?) {
        switch SizePercentValidation.parse(draft, locale: locale) {
        case .success(let value):
            committed = value
            draft = String(value)
            error = nil
            return (value, nil)
        case .failure(let failure):
            let announcement = error == failure ? nil : failure.message
            error = failure
            return (nil, announcement)
        }
    }

    /// The model's value replaces the draft: a stepper click, an edit elsewhere, or a build starting or ending.
    mutating func syncFromExternal(_ value: Int) {
        committed = value
        draft = String(value)
        error = nil
    }

    /// Escape: back to the committed value.
    mutating func revert() {
        draft = String(committed)
        error = nil
    }
}
