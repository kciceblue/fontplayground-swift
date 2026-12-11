import AppKit
import Foundation
import SwiftUI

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
    /// ("1,000" in English, "1.000" in German) and other digit systems. A strict formatter keeps those
    /// without the format style's lenient prefix parsing ("12.5" → 12, "100abc" → 100).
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

struct SizePercentFieldState: Equatable, Sendable {
    var committed: Int
    var draft: String
    var error: SizePercentValidation.Failure?

    init(committed: Int) {
        self.committed = committed
        self.draft = String(committed)
        self.error = nil
    }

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

    mutating func syncFromExternal(_ value: Int) {
        committed = value
        draft = String(value)
        error = nil
    }

    mutating func revert() {
        draft = String(committed)
        error = nil
    }
}

@MainActor struct SizePercentField: View {
    let title: String
    let value: Int
    let step: Int
    let helpText: String
    let accessibilityLabel: String
    let alignment: HorizontalAlignment
    let onCommit: (Int) -> Void
    let announce: @MainActor (String) -> Void
    @State private var fieldState: SizePercentFieldState
    @FocusState private var isFocused: Bool
    @Environment(\.locale) private var locale

    init(
        title: String,
        value: Int,
        step: Int,
        helpText: String,
        accessibilityLabel: String,
        alignment: HorizontalAlignment = .leading,
        announce: @escaping @MainActor (String) -> Void = SizePercentField.postAnnouncement,
        onCommit: @escaping (Int) -> Void
    ) {
        self.title = title
        self.value = value
        self.step = step
        self.helpText = helpText
        self.accessibilityLabel = accessibilityLabel
        self.alignment = alignment
        self.announce = announce
        self.onCommit = onCommit
        _fieldState = State(initialValue: SizePercentFieldState(committed: value))
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 4) {
            HStack(spacing: 4) {
                TextField(title, text: $fieldState.draft)
                    .labelsHidden()
                    .frame(width: 52)
                    .focused($isFocused)
                    .onSubmit { commit() }
                    .onExitCommand { fieldState.revert() }
                    .onChange(of: isFocused) { _, focused in
                        if !focused { commit() }
                    }
                    .accessibilityLabel(accessibilityLabel)
                    .accessibilityHint(SizePercentText.rangeAccessibilityHint)
                Text(SizePercentText.percentSuffix)
                    .accessibilityHidden(true)
                Stepper(
                    title,
                    value: Binding(
                        get: { min(SizePercentValidation.maximum, max(SizePercentValidation.minimum, value)) },
                        set: { newValue in
                            fieldState.syncFromExternal(newValue)
                            onCommit(newValue)
                        }
                    ),
                    in: SizePercentValidation.range,
                    step: step
                )
                .labelsHidden()
                .accessibilityLabel(accessibilityLabel)
                .accessibilityHint(SizePercentText.rangeAccessibilityHint)
                .accessibilityValue(AdvancedText.percent(value))
            }
            .help(helpText)
            if let error = fieldState.error {
                Label(error.message, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(SizePercentText.rangeInstruction)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: value) { _, newValue in
            fieldState.syncFromExternal(newValue)
        }
    }

    private func commit() {
        let result = fieldState.commit(locale: locale)
        if let newValue = result.committedValue {
            onCommit(newValue)
        }
        if let announcement = result.announcement {
            announce(announcement)
        }
    }

    static func postAnnouncement(_ message: String) {
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }
}
