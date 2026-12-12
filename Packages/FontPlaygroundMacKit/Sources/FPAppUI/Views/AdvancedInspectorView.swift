import FPCore
import SwiftUI

public struct AdvancedInspectorView: View {
    let model: AppModel
    @State private var swaps: [WeightSwap] = []
    @State private var previousRecipe: Recipe?
    @State private var recipeWithSwaps: Recipe?
    @State private var defaultSizeFieldIdentity = 0
    public init(model: AppModel) {
        self.model = model
    }
    public var body: some View {
        let state = AdvancedIntents.state(model)
        Form {
            Section(AdvancedText.who) {
                ForEach(state.rows) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        if row.isCovered {
                            Picker(
                                row.label,
                                selection: Binding(
                                    get: { row.selectedIndex },
                                    set: { AdvancedIntents.pin(model, group: row.id, choiceIndex: $0) })
                            ) {
                                ForEach(Array(row.choices.enumerated()), id: \.offset) { index, choice in
                                    Text(choice.title).tag(index).selectionDisabled(choice.isDisabled)
                                }
                            }.pickerStyle(.menu).accessibilityLabel(row.label).accessibilityValue(row.drawnByText).help(
                                AdvancedText.drawnByHelp
                            ).disabled(!state.controlsEnabled)
                        } else {
                            LabeledContent(row.label, value: row.drawnByText)
                        }
                        Text(row.countsText).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Toggle(
                    AdvancedText.showAll(ScriptGroup.allCases.count),
                    isOn: Binding(
                        get: { model.settings.showAllScriptGroups }, set: { model.settings.showAllScriptGroups = $0 })
                ).help(AdvancedText.showAllHelp)
            }
            Section(AdvancedText.lineSpacingSection) {
                Picker(
                    AdvancedText.lineSpacing,
                    selection: Binding(
                        get: { state.lineSpacingIndex }, set: { AdvancedIntents.lineSpacing(model, index: $0) })
                ) {
                    ForEach(Array(state.lineSpacingChoices.enumerated()), id: \.offset) { index, title in
                        Text(title).tag(index)
                    }
                }.pickerStyle(.menu).help(AdvancedText.lineSpacingHelp).disabled(!state.lineSpacingEnabled)
            }
            Section {
                Picker(
                    AdvancedText.defaultBoldness,
                    selection: Binding(
                        get: { state.weightIndex }, set: { applyDefaults(weightIndex: $0, sizePercent: nil) })
                ) {
                    ForEach(Array(state.weightChoices.enumerated()), id: \.offset) { index, choice in
                        Text(choice.title).tag(index)
                    }
                }.pickerStyle(.menu).help(AdvancedText.defaultBoldnessHelp).disabled(!state.controlsEnabled)
                LabeledContent(AdvancedText.defaultSize) {
                    PercentStepperField(
                        title: AdvancedText.defaultSize,
                        value: state.sizePercent,
                        step: 1,
                        accessibilityLabel: AdvancedText.defaultSizeAccessibilityLabel,
                        alignment: .trailing,
                        announce: { model.announceSizeFieldError($0) },
                        onCommit: { applyDefaults(weightIndex: nil, sizePercent: $0) }
                    )
                    .id(defaultSizeFieldIdentity)
                }.help(AdvancedText.defaultSizeHelp).disabled(!state.controlsEnabled)
                ForEach(Array(AdvancedModel.weightSwapNotes(swaps).enumerated()), id: \.offset) { _, note in
                    HStack(alignment: .firstTextBaseline) {
                        Text(note).font(.callout).foregroundStyle(.secondary)
                        Button(AdvancedText.undo) { undoDefaults() }.buttonStyle(.link).disabled(!state.controlsEnabled)
                    }
                }
            } header: {
                Text(AdvancedText.defaults).accessibilityAddTraits(.isHeader)
            } footer: {
                Text(AdvancedText.defaultsNote)
            }
            Section(AdvancedText.lastBuild) {
                ScrollView {
                    Text(verbatim: state.reportText).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 240)
            }
        }.formStyle(.grouped)
            .onChange(of: model.structuralRecipe) { old, recipe in
                if recipe != recipeWithSwaps { swaps = []; previousRecipe = nil; recipeWithSwaps = nil }
                if Self.startedOver(from: old, to: recipe) { defaultSizeFieldIdentity += 1 }
            }
    }
    /// Start Over usually leaves the default size at 100 %, so the field sees no new value. Recreate it when the
    /// recipe becomes fresh, so a rejected draft doesn't outlive the fonts it was typed for; other edits keep it.
    static func startedOver(from old: Recipe, to recipe: Recipe) -> Bool {
        func isFresh(_ recipe: Recipe) -> Bool {
            var fresh = recipe
            fresh.reset()
            return recipe == fresh
        }
        return isFresh(recipe) && !isFresh(old)
    }
    private func applyDefaults(weightIndex: Int?, sizePercent: Int?) {
        let previous = model.structuralRecipe
        let result = AdvancedIntents.applyDefaults(model, weightIndex: weightIndex, sizePercent: sizePercent)
        if !result.isEmpty { previousRecipe = previous; recipeWithSwaps = model.structuralRecipe; swaps = result }
    }
    private func undoDefaults() {
        guard let previousRecipe else { return }
        model.edit {
            let sampleText = $0.sampleText
            $0 = previousRecipe
            $0.setSampleText(sampleText)
        }
        swaps = []; self.previousRecipe = nil; recipeWithSwaps = nil
    }
}
