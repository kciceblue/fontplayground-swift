import FPCore
import SwiftUI

struct PreviewSizeReadout: View {
    let pointSize: Int
    @ScaledMetric(relativeTo: .body) private var minWidth: CGFloat = 42
    @Environment(\.editingTextScale) private var scale
    var body: some View {
        Text(PreviewText.sizeText(pointSize)).font(.scaledSystem(size: NSFont.systemFontSize * scale))
            .monospacedDigit().fixedSize().frame(minWidth: minWidth * scale, alignment: .trailing)
    }
}

public struct PreviewPane: View {
    @Bindable var model: AppModel
    @Environment(\.editingTextScale) private var textScale
    public init(model: AppModel) { self.model = model }
    public var body: some View {
        let configuration = model.previewConfiguration
        VStack(spacing: textScale > 1 ? 6 : 10) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    heading; controls
                }
                VStack(alignment: .leading, spacing: 8) {
                    heading
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            colourToggle; Spacer(); samples
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            colourToggle; samples
                        }
                    }
                    sizeControls
                }
            }
            if let trial = model.trial {
                Text(trial.banner).frame(maxWidth: .infinity, alignment: .leading).padding(8).background(
                    .tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            // Above the editor, not over it: wrapped text at half-screen width ran under an overlaid badge.
            if case .built(let built, _) = configuration.mode {
                HStack {
                    Spacer()
                    Label(PreviewText.builtBadge, systemImage: "checkmark.seal").font(.caption).padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.regularMaterial, in: Capsule()).help(
                            Text(PreviewText.builtHelp(built.displayName))
                        )
                        .accessibilityLabel(Text(PreviewText.builtBadgeAccessibilityLabel))
                        .allowsHitTesting(false)
                }
            }
            PreviewTextEditorHost(model: model, configuration: configuration)
                .overlay(alignment: .topLeading) {
                    PreviewPlaceholderOverlay(model: model)
                }
            if configuration.mix != nil {
                // A trial mix has no tallies of its own (mix and trial are the only modes with a mix).
                CaretAttributionReadout(model: model, showsDraws: model.trial == nil)
            }
            PreviewMissingNoteView(model: model, configuration: configuration)
        }.padding(.horizontal, 12).padding(.vertical, textScale > 1 ? 8 : 12)
    }
    private var heading: some View {
        HStack {
            Text(PreviewText.title).accessibilityAddTraits(.isHeader).font(.headline);
            Text(PreviewText.hint).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1); Spacer(minLength: 0)
        }
    }
    private var controls: some View {
        HStack(spacing: 8) {
            colourToggle; sizeControls; samples
        }.fixedSize(horizontal: true, vertical: false)
    }
    private var colourToggle: some View {
        Toggle(PreviewText.colourByFont, isOn: $model.colourByFont).toggleStyle(.button).help(
            Text(PreviewText.colourHelp))
    }
    @MainActor static func previewPointSizeBinding(for model: AppModel) -> Binding<Double> {
        Binding(
            get: { Double(model.previewPointSize) },
            set: {
                let next = Int($0.rounded())
                if model.previewPointSize != next {
                    model.previewPointSize = next
                }
            })
    }
    private var sizeControls: some View {
        HStack(spacing: 8) {
            Text(PreviewText.size)
            Slider(value: Self.previewPointSizeBinding(for: model), in: 10...96)
                .frame(width: 140).accessibilityLabel(Text(PreviewText.sizeAccessibilityLabel)).accessibilityValue(
                    Text(PreviewText.sizeAccessibilityValue(model.previewPointSize)))
            PreviewSizeReadout(pointSize: model.previewPointSize)
        }.fixedSize(horizontal: true, vertical: false)
    }
    private var samples: some View {
        PreviewSampleMenu(model: model)
    }
}

/// Triggers `PreviewTextEditor.updateNSView` on configuration or external sample-text edits, never on editor typing.
@MainActor struct PreviewTextEditorHost: View {
    let model: AppModel
    let configuration: PreviewConfiguration
    var body: some View {
        PreviewTextEditor(
            model: model, configuration: configuration, externalSampleTextRevision: model.externalSampleTextRevision)
    }
}

/// Observes `previewSampleText` on its own so typing does not re-evaluate `PreviewPane.body`.
@MainActor struct PreviewPlaceholderOverlay: View {
    let model: AppModel
    var body: some View {
        if model.previewSampleText.isEmpty {
            Text(PreviewText.placeholder).foregroundStyle(Color(nsColor: MixPalette.placeholderText))
                .padding(14).allowsHitTesting(false)
        }
    }
}

/// Observes `previewSampleText` on its own so typing does not re-evaluate `PreviewPane.body`.
@MainActor struct PreviewSampleMenu: View {
    let model: AppModel
    var body: some View {
        let label = PreviewText.sampleSelectionLabel(model.previewSampleText)
        Menu(label) {
            ForEach(Samples.presets, id: \.id) { preset in
                Button(ModelText.samplePresetLabel(preset.id)) { model.applySample(id: preset.id) }
            }
        }.fixedSize(horizontal: true, vertical: false).help(Text(PreviewText.sampleHelp))
            .accessibilityLabel(Text(PreviewText.sampleText)).accessibilityValue(Text(label))
            .accessibilityInputLabels(PreviewText.sampleInputLabels(label).map { Text($0) })
    }
}

/// Observes `missingNote` on its own so typing does not re-evaluate `PreviewPane.body` or `PreviewTextEditor`.
@MainActor struct PreviewMissingNoteView: View {
    let model: AppModel
    let configuration: PreviewConfiguration
    var body: some View {
        if let note = model.missingNote(for: configuration) {
            MissingNoteStrip(note: note, disabled: model.isBuilding) { model.openPicker(note.request) }
        }
    }
}

/// Reads the caret itself, so a caret-only move re-evaluates this view, not `PreviewPane.body` and its missing note.
struct CaretAttributionReadout: View {
    let model: AppModel
    let showsDraws: Bool
    var body: some View {
        if let attribution = model.previewCaretAttribution {
            // Dropped rather than squeezed when the pane is short: the strip must not raise the window's minimum
            // content size (MainWindowGeometry.minContentSize, PolishOffscreenTests).
            ViewThatFits(in: .vertical) {
                CaretAttributionStrip(
                    attribution: attribution, colourByFont: model.colourByFont, draws: draws(attribution))
                Color.clear.frame(height: 0).accessibilityHidden(true)
            }
        }
    }
    private func draws(_ attribution: PreviewCaretAttribution) -> String? {
        guard showsDraws, case .attributed(let token, _, _) = attribution,
            model.structuralAnalysis.tallies.indices.contains(token.materialIndex)
        else { return nil }
        return ModelText.draws(Languages.namedGroups(model.structuralAnalysis.tallies[token.materialIndex]))
    }
}

struct CaretAttributionStrip: View {
    let attribution: PreviewCaretAttribution
    let colourByFont: Bool
    let draws: String?

    var body: some View {
        let description = PreviewText.caretAttributionText(attribution, draws: draws)
        HStack(spacing: 8) {
            switch attribution {
            case .attributed(let token, _, _):
                MixAttributionBadge(token: token, showsColour: colourByFont)
            case .missing:
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(Color(nsColor: MixPalette.warningText))
                    .accessibilityHidden(true)
            }
            Text(description)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: MixPalette.cardStroke), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(PreviewText.runAccessibilityLabel(attribution, showsPattern: colourByFont))
        .accessibilityValue(description)
    }
}

struct MissingNoteStrip: View {
    let note: MissingNote
    let disabled: Bool
    let action: () -> Void
    var body: some View {
        HStack(alignment: .top) {
            Text(note.text).frame(maxWidth: .infinity, alignment: .leading);
            // WP-701 finding G: at half-screen width the button was squeezed to "Add a font for Chines…";
            // the note wraps instead.
            Button(note.buttonTitle, action: action).buttonStyle(.bordered).disabled(disabled).fixedSize()
        }
        .padding(10).background(.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }
}
