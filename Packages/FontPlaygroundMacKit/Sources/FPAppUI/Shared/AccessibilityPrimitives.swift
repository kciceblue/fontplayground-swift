import AppKit
import SwiftUI

// Native macOS may leave ScaledMetric unchanged. Keep the editing controls independently adjustable.
private struct EditingTextScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    var editingTextScale: CGFloat {
        get { self[EditingTextScaleKey.self] }
        set { self[EditingTextScaleKey.self] = newValue }
    }
}

/// A numbered step badge whose capsule grows with Dynamic Type instead of clipping digits in a fixed circle.
@MainActor public struct ScalableStepBadge: View {
    let step: Int
    let filled: Bool
    @Environment(\.editingTextScale) private var scale
    @ScaledMetric(relativeTo: .caption) private var minSize: CGFloat = 22
    @ScaledMetric(relativeTo: .caption) private var horizontalPadding: CGFloat = 6

    public init(_ step: Int, filled: Bool) {
        self.step = step
        self.filled = filled
    }

    public var body: some View {
        Text(verbatim: step.formatted(.number))
            .font(.scaledSystem(size: NSFont.smallSystemFontSize * scale, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(filled ? Color.white : Color.secondary)
            .padding(.horizontal, horizontalPadding * scale)
            .frame(minWidth: minSize * scale, minHeight: minSize * scale)
            .background(Capsule().fill(filled ? Color.accentColor : .clear))
            .overlay(
                Capsule().stroke(
                    filled ? Color.clear : Color(nsColor: MixPalette.cardStroke),
                    lineWidth: 1)
            )
            .fixedSize()
            .accessibilityHidden(true)
    }
}

@MainActor public struct SectionHeading: View {
    let title: String
    let font: Font

    public init(_ title: String, font: Font = .headline) {
        self.title = title
        self.font = font
    }

    public var body: some View {
        Text(title).font(font).accessibilityAddTraits(.isHeader)
    }
}

@MainActor public struct AccessibleProgressBar: View {
    let value: Double
    let total: Double
    let accessibilityLabel: String
    let accessibilityValue: String

    public init(
        value: Double,
        total: Double = 1.0,
        accessibilityLabel: String,
        accessibilityValue: String
    ) {
        self.value = value
        self.total = total
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityValue = accessibilityValue
    }

    public var body: some View {
        ProgressView(value: value, total: total)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(accessibilityValue)
    }
}

@MainActor public struct AccessibleIndeterminateProgressBar: View {
    let accessibilityLabel: String
    let accessibilityValue: String

    public init(
        accessibilityLabel: String,
        accessibilityValue: String
    ) {
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityValue = accessibilityValue
    }

    public var body: some View {
        ProgressView()
            .progressViewStyle(.linear)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(accessibilityValue)
    }
}

/// The shared size field: the recipe card's Size and the Advanced inspector's Default size. A text field, a "%"
/// suffix hidden from VoiceOver, a stepper, and the allowed range in caption text below. Only a whole number from
/// 10 to 1000 is committed (`SizePercentValidation`); anything else stays as typed, and an inline error replaces
/// the caption and is announced, instead of being clamped or reverted without a word (AGENTS.md rule 7).
@MainActor public struct PercentStepperField: View {
    let title: String
    let value: Int
    let step: Int
    let accessibilityLabel: String
    let alignment: HorizontalAlignment
    let announce: @MainActor (String) -> Void
    let onCommit: (Int) -> Void
    @State private var fieldState: PercentStepperFieldState
    @State private var fieldIdentity = 0
    @FocusState private var isFocused: Bool
    @ScaledMetric(relativeTo: .body) private var fieldMinWidth: CGFloat = 52
    @Environment(\.editingTextScale) private var scale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale

    /// `announce` speaks an error: the app passes `AppModel.announceSizeFieldError`, which goes through the
    /// announcement coordinator and `SystemActions.announce`; tests pass their own to observe it.
    public init(
        title: String,
        value: Int,
        step: Int = 1,
        accessibilityLabel: String,
        alignment: HorizontalAlignment = .leading,
        announce: @escaping @MainActor (String) -> Void,
        onCommit: @escaping (Int) -> Void
    ) {
        self.title = title
        self.value = value
        self.step = step
        self.accessibilityLabel = accessibilityLabel
        self.alignment = alignment
        self.announce = announce
        self.onCommit = onCommit
        _fieldState = State(initialValue: PercentStepperFieldState(committed: value))
    }

    public var body: some View {
        VStack(alignment: alignment, spacing: 4) {
            HStack(spacing: 4) {
                TextField(title, text: $fieldState.draft)
                    .labelsHidden()
                    .font(.scaledSystem(size: NSFont.systemFontSize * scale))
                    .frame(
                        minWidth: fieldMinWidth * scale, idealWidth: fieldMinWidth * scale,
                        maxWidth: fieldMinWidth * scale * 1.5
                    )
                    .id(fieldIdentity)
                    .focused($isFocused)
                    .onSubmit { commit() }
                    .onExitCommand { fieldState.revert() }
                    .onChange(of: isFocused) { _, focused in if !focused { commit() } }
                    .accessibilityLabel(accessibilityLabel)
                    .accessibilityHint(SizePercentText.rangeAccessibilityHint)
                Text(SizePercentText.percentSuffix).font(.scaledSystem(size: NSFont.systemFontSize * scale))
                    .accessibilityHidden(true)
                Stepper(
                    title,
                    value: Binding(
                        // A restored recipe can hold a size outside the range (scalePercent); show it without
                        // trapping the stepper.
                        get: { min(SizePercentValidation.maximum, max(SizePercentValidation.minimum, value)) },
                        set: { newValue in
                            fieldState.syncFromExternal(newValue)
                            onCommit(newValue)
                        }),
                    in: SizePercentValidation.range,
                    step: step
                )
                .labelsHidden()
                .accessibilityLabel(accessibilityLabel)
                .accessibilityHint(SizePercentText.rangeAccessibilityHint)
                // The committed size, not the draft: the stepper acts on the model value.
                .accessibilityValue(AdvancedText.percent(value))
            }
            if let error = fieldState.error {
                Label(error.message, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: MixPalette.errorText))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(SizePercentText.rangeInstruction)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: value) { _, newValue in fieldState.syncFromExternal(newValue) }
        // A build disables the field and the model refuses edits meanwhile, so `value` never changes and the line
        // above can't drop a refused draft. Show the kept value when the field is disabled and again when enabled.
        .onChange(of: isEnabled) { _, _ in showValue() }
    }

    private func commit() {
        guard isEnabled else { return showValue() }
        let result = fieldState.commit(locale: locale)
        if let newValue = result.committedValue { onCommit(newValue) }
        if let announcement = result.announcement { announce(announcement) }
    }

    private func showValue() {
        fieldState.syncFromExternal(value)
        // Recreate only the editor, so a field that still has focus shows the kept value too.
        fieldIdentity += 1
    }
}

@MainActor public struct AccessibleStatusDot: View {
    let color: Color
    let strokeColor: Color
    let size: CGFloat
    let isActive: Bool
    let accessibilityLabel: String

    public init(
        color: Color,
        strokeColor: Color,
        size: CGFloat = 9,
        isActive: Bool,
        accessibilityLabel: String
    ) {
        self.color = color
        self.strokeColor = strokeColor
        self.size = size
        self.isActive = isActive
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        let circle = Circle()
            .fill(isActive ? color : .clear)
            .overlay(Circle().stroke(strokeColor, lineWidth: 1))
            .frame(width: size, height: size)
        if isActive {
            circle
                .accessibilityLabel(accessibilityLabel)
                .accessibilityAddTraits(.isImage)
        } else {
            circle.accessibilityHidden(true)
        }
    }
}
