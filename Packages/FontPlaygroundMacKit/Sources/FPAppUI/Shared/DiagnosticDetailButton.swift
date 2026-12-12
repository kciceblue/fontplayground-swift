import SwiftUI

@MainActor public struct DiagnosticDetailButton: View {
    let title: String
    let popoverTitle: String
    let detailText: String
    let accessibilityHint: String
    let system: any SystemActions
    @State private var isPresented = false

    public static let cancelShortcut = KeyboardShortcut.cancelAction

    public init(
        title: String,
        popoverTitle: String,
        detailText: String,
        accessibilityHint: String,
        system: any SystemActions
    ) {
        self.title = title
        self.popoverTitle = popoverTitle
        self.detailText = detailText
        self.accessibilityHint = accessibilityHint
        self.system = system
    }

    public var body: some View {
        Button(title) { isPresented.toggle() }
            .buttonStyle(.link)
            .font(.caption)
            .fixedSize()
            // A hint, not a label: Voice Control users say the visible title (WCAG 2.5.3 Label in Name).
            .accessibilityHint(accessibilityHint)
            .popover(isPresented: $isPresented) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(popoverTitle)
                        .accessibilityAddTraits(.isHeader)
                        .font(.headline)
                    ScrollView {
                        Text(detailText)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 240)
                    HStack {
                        Button(ShellText.copy) { copyDetail() }
                        Spacer()
                        Button(ShellText.done) { isPresented = false }
                            .keyboardShortcut(Self.cancelShortcut)
                    }
                }
                .padding(12)
                .frame(minWidth: 320, idealWidth: 420, maxWidth: 520)
            }
    }
    func copyDetail() {
        // As in ReportSheet: confirm only a copy the pasteboard accepted.
        guard system.copyToPasteboard(detailText) else { return }
        system.announce(ShellText.detailCopied(popoverTitle), priority: .medium)
    }
}
