import AppKit
import CoreText
import FPCore
import FPMacServices
import SwiftUI

@MainActor struct FontCardView: View {
    let state: FontCardState
    let model: AppModel?
    let renderer: any FontRendering
    let colourByFont: Bool
    let isLocked: Bool
    let announce: @MainActor (String) -> Void
    let onAction: (RecipeAction) -> Void
    @State private var fontFailures = RecipeLabelFontFailures()
    @ScaledMetric(relativeTo: .title3) private var familyNameSize: CGFloat = 17
    @Environment(\.editingTextScale) private var textScale
    @ScaledMetric(relativeTo: .caption) private var nativeNameSize: CGFloat = 12

    init(
        state: FontCardState, model: AppModel? = nil, renderer: any FontRendering, colourByFont: Bool, isLocked: Bool,
        announce: @escaping @MainActor (String) -> Void, onAction: @escaping (RecipeAction) -> Void
    ) {
        self.state = state; self.model = model; self.renderer = renderer; self.colourByFont = colourByFont
        self.isLocked = isLocked; self.announce = announce; self.onAction = onAction
    }
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    dot
                    Text(state.role).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button(RecipeText.change) { onAction(.pick(state.changeRequest)) }.buttonStyle(.link).help(
                        RecipeText.changeHelp
                    ).accessibilityLabel(RecipeText.changeAccessibilityLabel(family: state.face.family))
                    IconMenu(
                        symbol: "ellipsis.circle",
                        label: RecipeText.moreActionsAccessibilityLabel(family: state.face.family)
                    ) {
                        actions
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    faceName(state.face.family, size: familyNameSize * textScale, own: state.nameInOwnFace)
                    if let native = state.nativeName {
                        faceName(native, size: nativeNameSize * textScale, own: state.nativeInOwnFace).foregroundStyle(
                            .secondary)
                    }
                }
                if let message = state.unavailableLine {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(Color(nsColor: MixPalette.warningText))
                        .fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent(RecipeText.style) {
                    Picker(
                        RecipeText.style,
                        selection: Binding(
                            get: { state.id },
                            set: { key in
                                if let face = state.styles.first(where: { $0.key == key }) {
                                    onAction(.chooseStyle(state.id, face))
                                }
                            })
                    ) {
                        ForEach(state.styles, id: \.key) { face in Text(face.style).tag(face.key).help(face.displayName)
                        }
                    }.pickerStyle(.menu).labelsHidden().help(RecipeText.styleHelp)
                        .accessibilityLabel(RecipeText.styleAccessibilityLabel(family: state.face.family))
                }
                if state.showsAdjustments { adjustments }
                Text(state.draws).font(.callout).foregroundStyle(.secondary).fixedSize(
                    horizontal: false, vertical: true)
                if let licence = state.licenceLine {
                    Text(licence).font(.callout).foregroundStyle(Color(nsColor: MixPalette.warningText))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let model, state.face.shapesGroups != nil {
                    FontCardShapingView(
                        model: model, faceKey: state.id,
                        appleOnlyEligible: state.face.aat.morx && state.face.otScripts.gsub.isEmpty,
                        onPick: { onAction(.pick($0)) })
                } else {
                    ForEach(state.shapingProblems, id: \.group) { problem in
                        VStack(alignment: .leading, spacing: 4) {
                            Label(problem.text, systemImage: "exclamationmark.triangle").font(.callout).fixedSize(
                                horizontal: false, vertical: true)
                            Button(problem.buttonTitle) { onAction(.pick(problem.request)) }.buttonStyle(.link)
                        }
                    }
                    if state.appleOnlyNote {
                        Text(RecipeText.appleOnly).font(.callout).foregroundStyle(.secondary).fixedSize(
                            horizontal: false, vertical: true)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .contextMenu { actions }
        .disabled(isLocked)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            RecipeText.cardAccessibilityLabel(role: state.role, family: state.face.family, style: state.face.style)
        )
        .accessibilityValue(state.draws)
    }
    @ViewBuilder private var dot: some View {
        if colourByFont {
            // D27: filled while Colour by Font is on, in every mode. The pill shows the font number that the caret
            // readout and the preview underlines refer to, so VoiceOver hears it as well.
            MixAttributionBadge(
                token: MixPalette.attributionToken(forMaterialAt: state.dotColourIndex), showsColour: true
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                RecipeText.dotAccessibilityLabel(
                    index: state.dotColourIndex, family: state.face.family, style: state.face.style)
            )
            .accessibilityAddTraits(.isImage)
        } else {
            // Off, the dot is an empty outline with no number: purely decorative, so AccessibleStatusDot hides it.
            AccessibleStatusDot(
                color: Color(nsColor: MixPalette.colour(forMaterialAt: state.dotColourIndex)),
                strokeColor: Color(nsColor: MixPalette.cardStroke),
                isActive: false,
                accessibilityLabel: RecipeText.dotAccessibilityLabel(index: state.dotColourIndex))
        }
    }
    @ViewBuilder private var actions: some View {
        if state.canMakeMain { Button(RecipeText.makeMain) { onAction(.makeMain(state.id)) } }
        Button(RecipeText.moveUp) { onAction(.moveUp(state.id)) }.disabled(!state.canMoveUp)
        Button(RecipeText.moveDown) { onAction(.moveDown(state.id)) }.disabled(!state.canMoveDown)
        Divider()
        Button(RecipeText.remove, role: .destructive) { onAction(.remove(state.id)) }
    }
    private func faceName(_ name: String, size: CGFloat, own: Bool) -> some View {
        let font: Font
        if own {
            do { font = Font(try renderer.font(for: .init(face: state.face, pointSize: size)).ctFont) } catch {
                fontFailures.record(error, face: state.id); font = .scaledSystem(size: size)
            }
        } else {
            font = .scaledSystem(size: size)
        }
        return Text(name).font(font).lineLimit(1).truncationMode(.tail).help(name)
    }
    private var adjustments: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(RecipeText.size) {
                PercentStepperField(
                    title: RecipeText.size,
                    value: state.sizePercent,
                    step: 5,
                    accessibilityLabel: RecipeText.sizeAccessibilityLabel(family: state.face.family),
                    announce: announce,
                    onCommit: { onAction(.setSizePercent(state.id, $0)) }
                ).help(RecipeText.sizeHelp)
            }
            LabeledContent(RecipeText.weight) {
                Picker(
                    RecipeText.weight,
                    selection: Binding(get: { state.weight }, set: { onAction(.setWeight(state.id, $0)) })
                ) {
                    ForEach(Array(RecipeText.weightMenuItems(selected: state.weight).enumerated()), id: \.offset) {
                        _, item in
                        Text(item.1).tag(item.0)
                    }
                }.pickerStyle(.menu).labelsHidden().help(RecipeText.weightHelp)
                    .accessibilityLabel(RecipeText.weightAccessibilityLabel(family: state.face.family))
            }
        }
    }
}

/// Observes sample-driven shaping warnings for a restricted face without rebuilding the parent card or calling
/// `FontRenderer.font(for:)` on preview keystrokes.
@MainActor struct FontCardShapingView: View {
    let model: AppModel
    let faceKey: FaceKey
    let appleOnlyEligible: Bool
    let onPick: (PickRequest) -> Void
    var body: some View {
        let problems = model.shapingProblemsByFaceKey[faceKey] ?? []
        ForEach(problems, id: \.group) { problem in
            VStack(alignment: .leading, spacing: 4) {
                Label(problem.text, systemImage: "exclamationmark.triangle").font(.callout).fixedSize(
                    horizontal: false, vertical: true)
                Button(problem.buttonTitle) { onPick(problem.request) }.buttonStyle(.link)
            }
        }
        if appleOnlyEligible && problems.isEmpty {
            Text(RecipeText.appleOnly).font(.callout).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
        }
    }
}

@MainActor private final class RecipeLabelFontFailures {
    private var reported: Set<FaceKey> = []
    func record(_ error: any Error, face: FaceKey) {
        guard reported.insert(face).inserted else { return }
        NSLog("Recipe label font unavailable at %@: %@", face.description, String(describing: error))
    }
}
