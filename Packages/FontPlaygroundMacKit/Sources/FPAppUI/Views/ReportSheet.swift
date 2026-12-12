import SwiftUI

@MainActor public struct ReportSheet: View {
    let text: String
    let system: any SystemActions
    @Environment(\.dismiss) private var dismiss
    public static let defaultShortcut = KeyboardShortcut.defaultAction
    public static let cancelShortcut = KeyboardShortcut.cancelAction
    public init(text: String, system: any SystemActions) { self.text = text; self.system = system }
    public var body: some View {
        VStack(alignment: .leading) {
            Text(ShellText.reportTitle).accessibilityAddTraits(.isHeader).font(.headline)
            ScrollView {
                Text(text).font(.system(.body, design: .monospaced)).textSelection(.enabled).frame(
                    maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button(ShellText.copy) { copyReport() }
                Spacer()
                Button(ShellText.done) { dismiss() }.keyboardShortcut(Self.defaultShortcut)
            }
        }
        .padding()
        .frame(minWidth: 520, idealWidth: 650, minHeight: 360, idealHeight: 520)
        .onExitCommand { dismiss() }
        .background {
            Button(ShellText.dismiss) { dismiss() }
                .keyboardShortcut(Self.cancelShortcut)
                .opacity(0)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .focusable(false)
                .accessibilityHidden(true)
        }
    }
    func copyReport() {
        // Confirm only what happened: a refused pasteboard write must not be announced as copied.
        guard system.copyToPasteboard(text) else { return }
        system.announce(ShellText.reportCopied, priority: .medium)
    }
}
