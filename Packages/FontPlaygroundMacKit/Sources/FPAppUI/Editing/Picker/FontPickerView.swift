import FPCore
import SwiftUI

public struct FontPickerView: View {
    let model: AppModel
    public static func showsDiagnosticTrigger(statusHelp: String) -> Bool {
        !statusHelp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    public init(model: AppModel) {
        self.model = model
    }
    public var body: some View {
        @Bindable var picker = model.picker
        // statusHelp formats one line per unreadable file; build it once per body, not per use.
        let statusHelp = picker.statusHelp
        VStack(alignment: .leading, spacing: 10) {
            Button {
                model.cancelPicker()
            } label: {
                Label(PickerText.back, systemImage: "chevron.backward")
            }.buttonStyle(.link)
            Text(picker.title).accessibilityAddTraits(.isHeader).font(.title3.weight(.semibold))
            SearchFieldView(model: picker, visibleRows: { picker.visibleRowCount() }).frame(height: 24)
            // The note sits under the menu: side by side they left the sidebar's menu too narrow for its title.
            VStack(alignment: .leading, spacing: 4) {
                Picker(PickerText.languageLabel, selection: $picker.languageID) {
                    ForEach(Languages.all, id: \.id) { language in
                        Text(ModelText.languageLabel(language.id)).tag(language.id.rawValue)
                    }
                }.pickerStyle(.menu).fixedSize().accessibilityLabel(PickerText.languageLabel)
                if picker.language.id != .any {
                    Text(PickerText.filterNote).font(.caption).foregroundStyle(.secondary)
                }
            }
            if picker.unshapableCount > 0 {
                Toggle(picker.unshapableTitle, isOn: $picker.showsUnshapable).toggleStyle(.checkbox)
            }
            FontListView(model: picker, cache: model.rowFontCache).frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Text(picker.statusText).font(.caption).foregroundStyle(.secondary).help(statusHelp)
                if Self.showsDiagnosticTrigger(statusHelp: statusHelp) {
                    DiagnosticDetailButton(
                        title: BuildText.details,
                        popoverTitle: PickerText.diagnosticsTitle,
                        detailText: statusHelp,
                        accessibilityHint: PickerText.diagnosticsAccessibilityHint,
                        system: model.services.system
                    )
                }
                if picker.status.isScanning {
                    AccessibleProgressBar(
                        value: Double(picker.status.done),
                        total: Double(max(1, picker.status.total)),
                        accessibilityLabel: PickerText.scanProgressAccessibilityLabel,
                        accessibilityValue: PickerText.scanProgressAccessibilityValue(
                            done: picker.status.done, total: picker.status.total, locale: picker.locale)
                    ).frame(width: 120)
                }
            }
            if let row = picker.currentRow, row.styles.count > 1 {
                Picker(
                    PickerText.style,
                    selection: Binding<FaceKey?>(
                        get: { picker.currentFace?.key },
                        set: { key in
                            picker.chosenStyle = row.styles.first { $0.key == key }
                        })
                ) {
                    ForEach(row.styles, id: \.key) { face in Text(face.style).tag(Optional(face.key)) }
                }.pickerStyle(.menu).fixedSize()
            }
            HStack {
                Spacer()
                Button(PickerText.cancel) { model.cancelPicker() }.keyboardShortcut(.cancelAction)
                let displayedFace = picker.currentFace
                Button(picker.useTitle) {
                    guard picker.isUseEnabled, picker.currentFace == displayedFace else { return }
                    picker.choose()
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(!picker.isUseEnabled)
            }
        }.padding(12)
            .onChange(of: model.catalogFaces) { _, faces in picker.catalogChanged(faces, status: model.catalogStatus) }
            .onChange(of: model.catalogStatus) { _, status in picker.statusChanged(status) }
            .onDisappear { picker.cancel() }
    }
}
