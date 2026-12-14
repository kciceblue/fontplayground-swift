import FPCore
import SwiftUI

@MainActor public struct ActionBarView: View {
    let model: AppModel
    @FocusState private var nameFocused: Bool
    public static let primaryShortcut: KeyboardShortcut? = nil
    public static let cancelShortcut = KeyboardShortcut.cancelAction
    /// A saved path truncates in the middle (its tooltip has it all); other statuses wrap at half-screen width.
    public static func statusLineLimit(saved: Bool) -> Int { saved ? 1 : 3 }
    public init(model: AppModel) { self.model = model }
    public static func familyBinding(_ model: AppModel) -> Binding<String> {
        Binding(
            get: { model.structuralRecipe.names.family },
            set: { text in model.edit { $0.setFamily(text, byUser: true) } })
    }
    public static func styleBinding(_ model: AppModel) -> Binding<String> {
        Binding(
            get: { model.structuralRecipe.names.style },
            set: { text in model.edit { $0.setStyle(text, byUser: true) } })
    }
    public var body: some View {
        let state = model.build.actionBarState
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 14) {
                fields(state)
                status(state).frame(minWidth: 120)
                buttons(state, compact: false)
            }
            VStack(alignment: .leading, spacing: 10) {
                fields(state)
                HStack(spacing: 14) {
                    status(state).frame(minWidth: 120)
                    buttons(state, compact: false)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                fields(state)
                HStack(spacing: 10) {
                    status(state)
                    buttons(state, compact: true)
                }
            }
        }
        .padding(.vertical, 12).padding(.horizontal, 16)
        .background(.bar).overlay(alignment: .top) { Divider() }
        .onChange(of: model.build.nameFocusRequest) { _, _ in nameFocused = true }
    }
    private func fields(_ state: ActionBarState) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(BuildText.name).font(.caption).foregroundStyle(.secondary)
                TextField(BuildText.namePlaceholder, text: Self.familyBinding(model))
                    .accessibilityLabel(BuildText.nameAccessibilityLabel).focused($nameFocused)
            }.frame(minWidth: 200, idealWidth: 230, maxWidth: 260)
            VStack(alignment: .leading, spacing: 3) {
                Text(BuildText.style).font(.caption).foregroundStyle(.secondary)
                TextField(BuildText.stylePlaceholder, text: Self.styleBinding(model))
                    .accessibilityLabel(BuildText.styleAccessibilityLabel)
            }.frame(minWidth: 90, idealWidth: 100, maxWidth: 120)
        }.disabled(!state.namesEditable)
    }
    private func status(_ state: ActionBarState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                switch state.tone {
                case .ok:
                    DecorativeSymbol("checkmark.circle.fill").foregroundStyle(Color(nsColor: MixPalette.successText))
                case .warn:
                    DecorativeSymbol("exclamationmark.triangle.fill")
                        .foregroundStyle(Color(nsColor: MixPalette.warningText))
                case .danger:
                    DecorativeSymbol("xmark.octagon.fill").foregroundStyle(Color(nsColor: MixPalette.errorText))
                default: EmptyView()
                }
                statusText(state)
            }
            if let progress = state.progress {
                switch progress {
                case .determinate(let value):
                    AccessibleProgressBar(
                        value: value,
                        accessibilityLabel: BuildText.progressAccessibilityLabel,
                        accessibilityValue: BuildText.progressAccessibilityValue(value))
                case .indeterminate:
                    AccessibleIndeterminateProgressBar(
                        accessibilityLabel: state.status,
                        accessibilityValue: BuildText.progressInProgressAccessibilityValue)
                }
            } else {
                ForEach(Array(state.detailLines.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    ForEach(Array(state.links.enumerated()), id: \.offset) { _, link in
                        Button(linkTitle(link)) { follow(link) }.buttonStyle(.link).font(.caption)
                    }
                    if let savedPath = state.savedPath {
                        DiagnosticDetailButton(
                            title: BuildText.fullPath,
                            popoverTitle: BuildText.savedPathTitle,
                            detailText: savedPath,
                            accessibilityHint: BuildText.fullPathAccessibilityHint,
                            system: model.services.system
                        )
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    // The saved path comes from the same ActionBarState branch as "Saved to", so a stale copy's path never
    // truncates, labels or explains an unrelated status.
    @ViewBuilder private func statusText(_ state: ActionBarState) -> some View {
        let base = Text(state.status)
            .lineLimit(Self.statusLineLimit(saved: state.savedPath != nil))
            .truncationMode(state.savedPath != nil ? .middle : .tail)
            .fixedSize(horizontal: false, vertical: true)
            .help(state.savedPath ?? state.status)
        if let savedPath = state.savedPath {
            base.accessibilityValue(savedPath)
        } else {
            base
        }
    }
    private func buttons(_ state: ActionBarState, compact: Bool) -> some View {
        HStack(spacing: 8) {
            if state.showsCancel {
                Button(BuildText.cancel) { model.build.cancel() }.disabled(!state.cancelEnabled)
                    .keyboardShortcut(Self.cancelShortcut)
            }
            if state.showsSaveCopy && !compact {
                Button(BuildText.saveCopy) { model.build.saveCopy() }.disabled(!state.saveCopyEnabled)
            }
            // Compact lets the button shrink to its title, leaving the wrapping status room for two lines.
            Button {
                model.build.install()
            } label: {
                HStack {
                    if state.primaryIsDone { DecorativeSymbol("checkmark") }
                    Text(state.primaryTitle)
                }.frame(minWidth: compact ? nil : 140)
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!state.primaryEnabled)
        }.fixedSize()
    }
    private func linkTitle(_ link: ActionBarState.LinkKind) -> String {
        switch link {
        case .showInFinder: BuildText.showInFinder
        case .openInFontBook: BuildText.openInFontBook
        case .uninstall: BuildText.uninstall
        case .notes(let count): BuildText.notes(count.formatted(.number))
        case .details: BuildText.details
        }
    }
    private func follow(_ link: ActionBarState.LinkKind) {
        switch link {
        case .showInFinder: model.build.showInFinder()
        case .openInFontBook: model.build.openInFontBook()
        case .uninstall: model.build.uninstall()
        case .notes, .details: model.build.showReport()
        }
    }
}
