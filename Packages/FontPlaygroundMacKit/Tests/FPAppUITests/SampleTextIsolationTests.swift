import AppKit
import FPCore
import FPMacServices
import Foundation
import Observation
import SwiftUI
import Testing

@testable import FPAppUI

@Suite(.serialized) @MainActor struct SampleTextIsolationTests {
    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    private func trackInvalidation(_ body: () -> Void) -> AtomicCounter {
        let counter = AtomicCounter()
        withObservationTracking {
            body()
        } onChange: {
            counter.increment()
        }
        return counter
    }

    @Test func unmatchedPickerSearchObservesTheAppliedTerm() {
        let picker = PickerTestFaces.model("latin")
        defer { picker.cancel() }
        picker.query = "absent-first"
        picker.setTypedQuery("absent-second")
        let updates = trackInvalidation { _ = picker.statusText }
        #expect(picker.statusText.contains("absent-first"))
        picker.flushPendingQuery()
        #expect(updates.count == 1 && picker.statusText.contains("absent-second"))
    }

    @Test func typingDoesNotInvalidateSidebarCommandsActionBarOrPreviewPane() async throws {
        let r = try BuildTestRig()
        defer { r.cleanup() }
        try await r.forge()
        #expect(r.build.isFresh)

        let editor = PreviewTextEditor.makeEditor(model: r.model)
        defer { withExtendedLifetime(editor.scrollView) {} }

        let recipeColumn = RecipeColumn(model: r.model)
        let actionBar = ActionBarView(model: r.model)
        let commands = AppCommands(model: r.model)
        let previewPane = PreviewPane(model: r.model)
        let editorHost = PreviewTextEditorHost(model: r.model, configuration: r.model.previewConfiguration)
        let inspector = AdvancedInspectorView(model: r.model)

        let columnInvalidations = trackInvalidation { _ = recipeColumn.body }
        let actionBarInvalidations = trackInvalidation { _ = actionBar.body }
        let commandsInvalidations = trackInvalidation { _ = commands.body }
        let previewPaneInvalidations = trackInvalidation { _ = previewPane.body }
        let editorHostInvalidations = trackInvalidation { _ = editorHost.body }
        let inspectorInvalidations = trackInvalidation { _ = inspector.body }

        let fileExistsBefore = r.build.fileExistsCheckCount
        let commandStateBefore = r.model.commandStateEvaluationCount
        let syncBefore = editor.coordinator.sampleTextSyncCount

        let end = NSRange(location: NSNotFound, length: 0)
        for index in 0..<100 {
            editor.textView.insertText(index.isMultiple(of: 2) ? "a" : "b", replacementRange: end)
        }

        #expect(columnInvalidations.count == 0)
        #expect(actionBarInvalidations.count == 0)
        #expect(commandsInvalidations.count == 0)
        #expect(previewPaneInvalidations.count == 0)
        #expect(editorHostInvalidations.count == 0)
        #expect(inspectorInvalidations.count == 0)
        #expect(r.build.fileExistsCheckCount == fileExistsBefore)
        #expect(r.model.commandStateEvaluationCount == commandStateBefore)
        #expect(editor.coordinator.sampleTextSyncCount == syncBefore)
        #expect(r.model.recipe.sampleText == editor.textView.string)
        #expect(RecipeDocument(recipe: r.model.recipe).sampleText == editor.textView.string)

        // Structural edits still invalidate every structural observer immediately.
        r.model.edit { $0.setFamily("Renamed Mix", byUser: true) }
        #expect(columnInvalidations.count == 1)
        #expect(actionBarInvalidations.count == 1)
        #expect(commandsInvalidations.count == 1)
        #expect(previewPaneInvalidations.count == 1)
        #expect(inspectorInvalidations.count == 1)
    }

    @Test func restoringCanonicallyEquivalentSampleUpdatesStorageAnalysisAndPreview() throws {
        let rig = try ShellRig()
        let model = AppModel(services: rig.services)
        defer { model.prepareForTermination() }
        model.edit {
            $0.add(ShellFaces.make(text: "a\u{e9}"))
            $0.setSampleText("a\u{e9}")
        }
        let before = model.sampleTextRevision
        let editor = PreviewTextEditor.makeEditor(model: model)
        defer { withExtendedLifetime(editor.scrollView) {} }
        var restored = model.recipe
        let changed = restored.setSampleText("ae\u{301}")
        #expect(changed)
        model.recipe = restored
        editor.coordinator.refresh()
        #expect(model.sampleTextRevision == before + 1)
        #expect(model.lastAnalysisStage == .sampleTextOnly)
        #expect(model.analysis == restored.analyze())
        #expect(!model.analysis.missingSampleCharacters.isEmpty)
        #expect(editor.textView.string.unicodeScalars.map(\.value) == [97, 101, 769])
        #expect(RecipeDocument(recipe: model.recipe).sampleText.unicodeScalars.map(\.value) == [97, 101, 769])
    }

    @Test func trialWarningObservesCanonicallyEquivalentSampleEdits() throws {
        let rig = try ShellRig()
        let model = AppModel(services: rig.services)
        defer { model.prepareForTermination() }
        model.edit {
            $0.add(ShellFaces.make(text: "a\u{e9}e\u{301}"))
            $0.setSampleText("a\u{e9}")
        }
        let trial = ShellFaces.make("Trial", path: "/fixture/Trial.ttf", text: "a\u{e9}")
        model.trial = PreviewTrial(mix: Mix(fonts: [.init(face: trial)]), banner: "Trying")
        let view = PreviewMissingNoteView(model: model, configuration: model.previewConfiguration)
        #expect(model.missingNote() == nil)
        let warning = trackInvalidation { _ = view.body }
        let recipe = trackInvalidation { _ = model.recipe }
        let structure = trackInvalidation { _ = model.structuralRecipe }
        let host = trackInvalidation { _ = model.externalSampleTextRevision }
        model.setSampleText("ae\u{301}", fromEditor: true)
        #expect(model.missingSampleCharacters.isEmpty)
        #expect(warning.count == 1 && recipe.count == 1)
        #expect(structure.count == 0 && host.count == 0)
        #expect(model.missingNote() != nil)
        let unchanged = trackInvalidation { _ = view.body }
        model.setSampleText("ae\u{301}", fromEditor: true)
        #expect(unchanged.count == 0)
    }
    @Test func applyingKoreanPresetReplacesDecomposedTextAndUndoRestoresExactScalars() throws {
        let sample = try #require(Samples.presets.first { $0.id == "korean" })
        let decomposed = sample.text.decomposedStringWithCanonicalMapping
        let fixtures = try PreviewFixtureFonts()
        let model = fixtures.model([fixtures.a], text: decomposed)
        let editor = PreviewTextEditor.makeEditor(model: model)
        defer { withExtendedLifetime(editor.scrollView) {} }
        let undo = try #require(editor.textView.undoManager)
        #expect(PreviewText.sampleSelectionLabel(model.previewSampleText) == "Custom Text")
        undo.beginUndoGrouping()
        model.applySample(id: sample.id)
        undo.endUndoGrouping()
        #expect(editor.textView.string.utf8.elementsEqual(sample.text.utf8))
        #expect(model.recipe.sampleText.utf8.elementsEqual(sample.text.utf8))
        #expect(PreviewText.sampleSelectionLabel(model.previewSampleText) == "Korean")
        undo.undo()
        #expect(editor.textView.string.utf8.elementsEqual(decomposed.utf8))
        #expect(model.recipe.sampleText.utf8.elementsEqual(decomposed.utf8))
        #expect(PreviewText.sampleSelectionLabel(model.previewSampleText) == "Custom Text")
    }
    @Test func weightUndoPreservesDecomposedSampleScalars() throws {
        let rig = try RecipeTestRig()
        defer { rig.cleanup() }
        rig.load(try RecipeTestFaces.basic(), sample: "\u{e9}")
        let before = rig.model.recipe
        rig.model.edit { $0.setDefaults(weight: 700, scale: 1) }
        rig.model.setSampleText("x")
        rig.model.setSampleText("e\u{301}")
        rig.model.edit { $0.restoreStructure(from: before) }
        #expect(rig.model.recipe.defaultWeight == before.defaultWeight)
        #expect(rig.model.recipe.sampleText.unicodeScalars.map(\.value) == [101, 769])
        #expect(rig.model.previewSampleText.unicodeScalars.map(\.value) == [101, 769])
    }

    @Test func fontCardViewDoesNotCallRendererOnPreviewTyping() throws {
        let rig = try RecipeTestRig()
        defer { rig.cleanup() }
        let faces = try RecipeTestFaces.coveredNames()
        rig.load(Array(faces.prefix(2)), catalog: faces, sample: "abc 漢")

        let editor = PreviewTextEditor.makeEditor(model: rig.model)
        defer { withExtendedLifetime(editor.scrollView) {} }

        let column = RecipeColumn(model: rig.model)
        let columnState = RecipeColumnState.make(
            recipe: rig.model.structuralRecipe, analysis: rig.model.structuralAnalysis,
            catalog: rig.model.faceCatalog, isBuilding: rig.model.isBuilding, includeSampleDerived: false)
        let cards = columnState.cards.map { card in
            FontCardView(
                state: card, model: rig.model, renderer: rig.model.renderer, colourByFont: rig.model.colourByFont,
                isLocked: columnState.isLocked, announce: { _ in }, onAction: { _ in })
        }

        let columnInvalidations = trackInvalidation { _ = column.body }
        let beforeCards = rig.renderer.calls.count
        let cardInvalidations = cards.map { card in trackInvalidation { _ = card.body } }
        let fontCallsBefore = rig.renderer.calls.count
        #expect(columnState.cards.allSatisfy { $0.nameInOwnFace })
        #expect(fontCallsBefore > beforeCards)

        let end = NSRange(location: NSNotFound, length: 0)
        for _ in 0..<100 {
            editor.textView.insertText("a", replacementRange: end)
        }

        #expect(columnInvalidations.count == 0)
        #expect(cardInvalidations.allSatisfy { $0.count == 0 })
        #expect(rig.renderer.calls.count == fontCallsBefore)
    }

    @Test func singleMaterialPromptAndShapingWarningsStayReactiveWithoutRebuildingCards() throws {
        let rig = try RecipeTestRig()
        defer { rig.cleanup() }
        let faces = try RecipeTestFaces.basic()
        let geeza = try RecipeTestFaces.geeza()

        // Single-material prompt updates its dedicated child view without invalidating RecipeColumn.
        rig.load([faces[0]], catalog: faces, sample: "abc")
        let editor = PreviewTextEditor.makeEditor(model: rig.model)
        defer { withExtendedLifetime(editor.scrollView) {} }

        let column = RecipeColumn(model: rig.model)
        let promptView = RecipePromptView(model: rig.model, isLocked: false, onPick: { _ in })
        let columnInvalidations = trackInvalidation { _ = column.body }
        let promptInvalidations = trackInvalidation { _ = promptView.body }

        let end = NSRange(location: NSNotFound, length: 0)
        editor.textView.insertText("b", replacementRange: end)
        #expect(columnInvalidations.count == 0)
        #expect(promptInvalidations.count == 0)
        #expect(rig.model.singleMaterialPrompt == nil)

        editor.textView.insertText("漢", replacementRange: end)
        #expect(columnInvalidations.count == 0)
        #expect(promptInvalidations.count == 1)
        #expect(rig.model.singleMaterialPrompt?.request == PickRequest(languageID: "chinese_s"))

        // Apple-only shaping warnings update only the restricted card's shaping child view.
        rig.load([faces[0], geeza], catalog: [faces[0], geeza], sample: "abc")
        editor.coordinator.refresh()

        let multiColumn = RecipeColumn(model: rig.model)
        let columnState = RecipeColumnState.make(
            recipe: rig.model.structuralRecipe, analysis: rig.model.structuralAnalysis,
            catalog: rig.model.faceCatalog, isBuilding: rig.model.isBuilding, includeSampleDerived: false)
        let latinCard = FontCardView(
            state: columnState.cards[0], model: rig.model, renderer: rig.model.renderer,
            colourByFont: rig.model.colourByFont, isLocked: false, announce: { _ in }, onAction: { _ in })
        let geezaCard = FontCardView(
            state: columnState.cards[1], model: rig.model, renderer: rig.model.renderer,
            colourByFont: rig.model.colourByFont, isLocked: false, announce: { _ in }, onAction: { _ in })
        let geezaShaping = FontCardShapingView(
            model: rig.model, faceKey: geeza.key, appleOnlyEligible: true, onPick: { _ in })

        let multiColumnInvalidations = trackInvalidation { _ = multiColumn.body }
        let latinCardInvalidations = trackInvalidation { _ = latinCard.body }
        let geezaCardInvalidations = trackInvalidation { _ = geezaCard.body }
        let geezaShapingInvalidations = trackInvalidation { _ = geezaShaping.body }
        let fontCallsBefore = rig.renderer.calls.count

        editor.textView.insertText("a", replacementRange: end)
        #expect(multiColumnInvalidations.count == 0)
        #expect(latinCardInvalidations.count == 0)
        #expect(geezaCardInvalidations.count == 0)
        #expect(geezaShapingInvalidations.count == 0)

        editor.textView.insertText("ا", replacementRange: end)
        #expect(multiColumnInvalidations.count == 0)
        #expect(latinCardInvalidations.count == 0)
        #expect(geezaCardInvalidations.count == 0)
        #expect(geezaShapingInvalidations.count == 1)
        #expect(rig.renderer.calls.count == fontCallsBefore)
        #expect(rig.model.shapingProblemsByFaceKey[geeza.key]?.count == 1)

        rig.model.recipe.setSampleText("abc")
        #expect(rig.model.shapingProblemsByFaceKey[geeza.key] == nil)
    }

    @Test func missingNoteReusesSingleScanInMixModeAndScansInTrialAndBuiltModes() throws {
        let fixtures = try PreviewFixtureFonts()
        let model = fixtures.model([fixtures.a, fixtures.b], text: "a漢")
        let scans = AtomicCounter()

        // .mix mode reuses missingSampleCharacters computed during sampleTextOnly analysis.
        PreviewConfiguration.$missingScalarsObserver.withValue({ scans.increment() }) {
            #expect(model.missingNote() == nil)
            model.recipe.setSampleText("a漢한")
            let korean = model.missingNote()
            #expect(korean?.request == PickRequest(languageID: "korean"))

            model.interfaceLanguage = .simplifiedChinese
            _ = model.missingNote()
        }
        #expect(scans.count == 0)

        // Canonically equal but scalar-different text still invalidates and reuses the single scan in .mix mode.
        let rig = try ShellRig()
        let canonicalModel = AppModel(services: rig.services)
        canonicalModel.edit {
            $0.add(ShellFaces.make(text: "a\u{E9}"))
            $0.setSampleText("a\u{E9}")
        }
        let canonicalScans = AtomicCounter()
        PreviewConfiguration.$missingScalarsObserver.withValue({ canonicalScans.increment() }) {
            #expect(canonicalModel.missingNote() == nil)
            canonicalModel.recipe.setSampleText("ae\u{301}")
            #expect(canonicalModel.missingNote() != nil)
        }
        #expect(canonicalScans.count == 0)

        // .trial mode performs full scanning against the trial mix.
        let trialScans = AtomicCounter()
        model.trial = PreviewTrial(mix: Mix(fonts: [.init(face: fixtures.a)]), banner: "Trying")
        PreviewConfiguration.$missingScalarsObserver.withValue({ trialScans.increment() }) {
            let note = model.missingNote()
            #expect(note != nil)
        }
        #expect(trialScans.count == 1)
        model.trial = nil

        // .built mode performs full scanning against built font coverage.
        let builtScans = AtomicCounter()
        model.builtFont = .init(
            url: URL(fileURLWithPath: fixtures.a.path), displayName: "Built", spec: model.forgeSpec)
        PreviewConfiguration.$missingScalarsObserver.withValue({ builtScans.increment() }) {
            let note = model.missingNote()
            #expect(note != nil)
        }
        #expect(builtScans.count == 1)
    }

    @Test func previewTextSubviewsReactWithoutInvalidatingPreviewPane() throws {
        let fixtures = try PreviewFixtureFonts()
        let model = fixtures.model([fixtures.a], text: "")
        let editor = PreviewTextEditor.makeEditor(model: model)
        defer { withExtendedLifetime(editor.scrollView) {} }

        let pane = PreviewPane(model: model)
        let placeholder = PreviewPlaceholderOverlay(model: model)
        let sampleMenu = PreviewSampleMenu(model: model)
        let missingView = PreviewMissingNoteView(model: model, configuration: model.previewConfiguration)

        let paneInvalidations = trackInvalidation { _ = pane.body }
        let placeholderInvalidations = trackInvalidation { _ = placeholder.body }
        let sampleMenuInvalidations = trackInvalidation { _ = sampleMenu.body }
        let missingInvalidations = trackInvalidation { _ = missingView.body }

        editor.textView.insertText("漢", replacementRange: NSRange(location: 0, length: 0))

        #expect(paneInvalidations.count == 0)
        #expect(placeholderInvalidations.count == 1)
        #expect(sampleMenuInvalidations.count == 1)
        #expect(missingInvalidations.count == 1)
        #expect(!model.previewSampleText.isEmpty)
        #expect(model.missingNote()?.request == PickRequest(languageID: "chinese_s"))
    }

    @Test func coordinatorEchoGuardSkipsRedundantRefreshAndSyncsExternalEdits() throws {
        let fixtures = try PreviewFixtureFonts()
        let model = fixtures.model([fixtures.a, fixtures.b], text: "ab")
        let editor = PreviewTextEditor.makeEditor(model: model)
        defer { withExtendedLifetime(editor.scrollView) {} }

        let host = PreviewTextEditorHost(model: model, configuration: model.previewConfiguration)
        let hostInvalidations = trackInvalidation { _ = host.body }

        editor.textView.insertText("c", replacementRange: NSRange(location: 2, length: 0))
        #expect(hostInvalidations.count == 0)

        let syncBefore = editor.coordinator.sampleTextSyncCount
        let caretBefore = editor.coordinator.caretAttributionUpdateCount
        editor.coordinator.refresh()
        #expect(editor.coordinator.sampleTextSyncCount == syncBefore)
        #expect(editor.coordinator.caretAttributionUpdateCount == caretBefore)

        // External sample text edits still trigger PreviewTextEditorHost and sync the text view.
        model.recipe.setSampleText("external")
        #expect(hostInvalidations.count == 1)
        editor.coordinator.refresh()
        #expect(editor.coordinator.sampleTextSyncCount == syncBefore + 1)
        #expect(editor.coordinator.caretAttributionUpdateCount == caretBefore + 1)
        #expect(editor.textView.string == "external")
    }
}
