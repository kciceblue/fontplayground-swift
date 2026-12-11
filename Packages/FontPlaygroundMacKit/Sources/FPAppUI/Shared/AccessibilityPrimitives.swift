import SwiftUI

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

@MainActor public struct PercentStepperField: View {
    let title: String
    let value: Int
    let step: Int
    let percentSuffix: String
    let accessibilityLabel: String
    let formattedValue: String
    let onCommit: (Int) -> Void
    @State private var draft: Int
    @State private var fieldIdentity = 0
    @FocusState private var isFocused: Bool
    @Environment(\.isEnabled) private var isEnabled

    public init(
        title: String,
        value: Int,
        step: Int = 1,
        percentSuffix: String = AdvancedText.percentSuffix,
        accessibilityLabel: String,
        formattedValue: String,
        onCommit: @escaping (Int) -> Void
    ) {
        self.title = title
        self.value = value
        self.step = step
        self.percentSuffix = percentSuffix
        self.accessibilityLabel = accessibilityLabel
        self.formattedValue = formattedValue
        self.onCommit = onCommit
        _draft = State(initialValue: value)
    }

    public var body: some View {
        HStack(spacing: 4) {
            TextField(title, value: $draft, format: .number)
                .labelsHidden()
                .frame(width: 52)
                .id(fieldIdentity)
                .focused($isFocused)
                .onSubmit { commit() }
                .onChange(of: isFocused) { _, focused in if !focused { commit() } }
                .accessibilityLabel(accessibilityLabel)
            Text(percentSuffix).accessibilityHidden(true)
            Stepper(
                title,
                value: Binding(get: { value }, set: { onCommit($0) }),
                in: 10...1000,
                step: step
            )
            .labelsHidden()
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(formattedValue)
        }
        .onChange(of: value) { _, newValue in draft = newValue }
        // A build disables the field and the model refuses edits meanwhile, so `value` never changes and the line
        // above can't drop a refused draft. Show the kept value when the field is disabled and again when enabled.
        .onChange(of: isEnabled) { _, _ in showValue() }
    }

    private func commit() {
        guard isEnabled else { return showValue() }
        let clamped = min(1000, max(10, draft))
        draft = clamped
        onCommit(clamped)
        // Recreate only the editor so an invalid numeric draft returns to the committed value.
        fieldIdentity += 1
    }

    private func showValue() {
        draft = value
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
