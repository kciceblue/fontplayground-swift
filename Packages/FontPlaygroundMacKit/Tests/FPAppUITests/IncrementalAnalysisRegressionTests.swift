import FPCore
import Foundation
import Testing

@testable import FPAppUI

@MainActor struct IncrementalAnalysisRegressionTests {
    @Test func faceCatalogRebuildsOnlyWhenCatalogFacesChange() throws {
        let rig = try RecipeTestRig()
        defer { rig.cleanup() }
        let faces = try RecipeTestFaces.basic()
        let model = rig.model

        #expect(model.faceCatalogBuildCount == 0)
        #expect(model.faceCatalog.faces.isEmpty)

        model.catalogFaces = faces
        #expect(model.faceCatalogBuildCount == 1)
        #expect(model.faceCatalog.faces == faces)

        // Assigning an equal array does not rebuild FaceCatalog.
        model.catalogFaces = faces
        #expect(model.faceCatalogBuildCount == 1)

        // Editing recipe, typing, adjusting weight/size, and reading state cause zero catalog rebuilds.
        model.edit {
            $0.add(faces[0])
            $0.add(faces[1])
        }
        model.recipe.setSampleText("abc 漢 مرحبا")
        _ = model.perform(.setWeight(faces[1].key, 700))
        _ = model.perform(.setSizePercent(faces[1].key, 115))
        _ = rig.state
        _ = AdvancedIntents.state(model)
        _ = model.previewConfiguration
        #expect(model.faceCatalogBuildCount == 1)

        // Updating catalogFaces with a different list rebuilds FaceCatalog once.
        model.catalogFaces = Array(faces.prefix(2))
        #expect(model.faceCatalogBuildCount == 2)
        #expect(model.faceCatalog.faces == Array(faces.prefix(2)))
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    @Test func keystrokeTriggersNoFullPlanCatalogRebuildOrInspectorRecompute() throws {
        let rig = try RecipeTestRig()
        defer { rig.cleanup() }
        let faces = try RecipeTestFaces.basic()
        rig.load(Array(faces.prefix(2)), catalog: faces, sample: "abc 漢")
        let model = rig.model

        // Prime the memoized AdvancedModel once.
        let initialInspector = AdvancedIntents.state(model)
        let catalogBuildsBefore = model.faceCatalogBuildCount
        let fullPlansBefore = model.fullPlanCount
        let inspectorBuildsBefore = model.advancedModelBuildCount
        let analysisRunsBefore = model.analysisRunCount
        let plannerCalls = AtomicCounter()

        // Simulate preview typing keystrokes.
        for suffix in ["!", "!?", "!? あ", "!? あ مرحبا"] {
            let (column, preview, inspector) = Planner.$planObserver.withValue({ plannerCalls.increment() }) {
                model.recipe.setSampleText("abc 漢" + suffix)
                return (rig.state, model.previewConfiguration, AdvancedIntents.state(model))
            }
            #expect(model.lastAnalysisStage == .sampleTextOnly)
            #expect(model.analysis == model.recipe.analyze())

            #expect(column.cards.count == 2)
            #expect(preview.mode == .mix(model.analysis.mix))
            #expect(inspector.rows == initialInspector.rows)
        }

        #expect(plannerCalls.count == 0)
        #expect(model.analysisRunCount == analysisRunsBefore + 4)
        #expect(model.fullPlanCount == fullPlansBefore)
        #expect(model.faceCatalogBuildCount == catalogBuildsBefore)
        #expect(model.advancedModelBuildCount == inspectorBuildsBefore)
    }

    @Test func weightScaleAndNameAdjustmentsSkipFullPlanAndCatalogRebuild() throws {
        let rig = try RecipeTestRig()
        defer { rig.cleanup() }
        let faces = try RecipeTestFaces.basic()
        rig.load(Array(faces.prefix(2)), catalog: faces, sample: "abc 漢")
        let model = rig.model

        let fullPlansBefore = model.fullPlanCount
        let catalogBuildsBefore = model.faceCatalogBuildCount
        let plannerCalls = AtomicCounter()

        Planner.$planObserver.withValue({ plannerCalls.increment() }) {
            _ = model.perform(.setSizePercent(faces[1].key, 120))
        }
        #expect(model.lastAnalysisStage == .adjustmentsOrNames)
        #expect(model.analysis == model.recipe.analyze())

        Planner.$planObserver.withValue({ plannerCalls.increment() }) {
            _ = model.perform(.setWeight(faces[1].key, 600))
        }
        #expect(model.lastAnalysisStage == .adjustmentsOrNames)
        #expect(model.analysis == model.recipe.analyze())

        Planner.$planObserver.withValue({ plannerCalls.increment() }) {
            _ = AdvancedIntents.applyDefaults(model, weightIndex: 5, sizePercent: 95)
        }
        #expect(model.lastAnalysisStage == .adjustmentsOrNames)
        #expect(model.analysis == model.recipe.analyze())

        Planner.$planObserver.withValue({ plannerCalls.increment() }) {
            model.edit { $0.setFamily(".Hidden") }
        }
        #expect(model.lastAnalysisStage == .adjustmentsOrNames)
        #expect(model.analysis == model.recipe.analyze())
        #expect(model.build.problem != nil)

        Planner.$planObserver.withValue({ plannerCalls.increment() }) {
            model.edit { $0.setFamily("Custom Mix") }
        }
        #expect(model.lastAnalysisStage == .adjustmentsOrNames)
        #expect(model.analysis == model.recipe.analyze())
        #expect(model.build.problem == nil)

        #expect(plannerCalls.count == 0)
        #expect(model.fullPlanCount == fullPlansBefore)
        #expect(model.faceCatalogBuildCount == catalogBuildsBefore)
    }

    @Test func advancedModelCacheInvalidatesOnRelevantStateChanges() throws {
        let rig = try RecipeTestRig()
        defer { rig.cleanup() }
        let faces = try RecipeTestFaces.basic()
        rig.load(Array(faces.prefix(2)), catalog: faces, sample: "abc 漢")
        let model = rig.model

        _ = AdvancedIntents.state(model)
        var expectedBuilds = model.advancedModelBuildCount

        // sampleText change does not invalidate.
        model.recipe.setSampleText("abc 漢 あ")
        _ = AdvancedIntents.state(model)
        #expect(model.advancedModelBuildCount == expectedBuilds)

        // showAllScriptGroups invalidates.
        model.settings.showAllScriptGroups = true
        let allRows = AdvancedIntents.state(model)
        expectedBuilds += 1
        #expect(model.advancedModelBuildCount == expectedBuilds)
        #expect(allRows.rows.count == ScriptGroup.allCases.count)

        // isBuilding invalidates.
        model.isBuilding = true
        let locked = AdvancedIntents.state(model)
        expectedBuilds += 1
        #expect(model.advancedModelBuildCount == expectedBuilds)
        #expect(!locked.controlsEnabled)
        model.isBuilding = false
        _ = AdvancedIntents.state(model)
        expectedBuilds += 1
        #expect(model.advancedModelBuildCount == expectedBuilds)

        // lastReport and lastErrorDetail invalidate.
        model.build.lastErrorDetail = "Build failed"
        let withError = AdvancedIntents.state(model)
        expectedBuilds += 1
        #expect(model.advancedModelBuildCount == expectedBuilds)
        #expect(withError.reportText == "Build failed")

        model.build.lastReport = ForgeReport(outputPath: "/tmp/out.ttf", totalCodepoints: 5, totalGlyphs: 6)
        let withReport = AdvancedIntents.state(model)
        expectedBuilds += 1
        #expect(model.advancedModelBuildCount == expectedBuilds)
        #expect(withReport.reportText != "Build failed")

        // Non-sampleText recipe fields invalidate.
        model.edit { $0.setPin(.latin, to: faces[1].key) }
        _ = AdvancedIntents.state(model)
        expectedBuilds += 1
        #expect(model.advancedModelBuildCount == expectedBuilds)

        model.edit { $0.setBase(faces[1].key) }
        _ = AdvancedIntents.state(model)
        expectedBuilds += 1
        #expect(model.advancedModelBuildCount == expectedBuilds)

        _ = AdvancedIntents.applyDefaults(model, weightIndex: 5, sizePercent: 95)
        _ = AdvancedIntents.state(model)
        expectedBuilds += 1
        #expect(model.advancedModelBuildCount == expectedBuilds)
    }

    @Test func typingPreservesMissingNoteSingleMaterialPromptAndShapingWarnings() throws {
        let rig = try RecipeTestRig()
        defer { rig.cleanup() }
        let faces = try RecipeTestFaces.basic()
        let geeza = try RecipeTestFaces.geeza()

        // Single-material prompt and PreviewText.missingNote update on typing.
        rig.load([faces[0]], catalog: faces, sample: "abc")
        #expect(rig.state.prompt == nil)
        #expect(PreviewText.missingNote(rig.model.previewConfiguration, text: rig.model.recipe.sampleText) == nil)

        rig.model.recipe.setSampleText("abc 漢")
        #expect(rig.model.analysis.missingSampleCharacters == ["漢"])
        #expect(rig.state.prompt?.request == PickRequest(languageID: "chinese_s"))
        #expect(PreviewText.missingNote(rig.model.previewConfiguration, text: rig.model.recipe.sampleText) != nil)

        // Apple-only shaping warnings update on typing even when analysis reuses plan.
        rig.load([faces[0], geeza], catalog: [faces[0], geeza], sample: "abc")
        #expect(rig.state.cards[1].shapingProblems.isEmpty)
        rig.model.recipe.setSampleText("abc ا")
        #expect(rig.model.lastAnalysisStage == .sampleTextOnly)
        #expect(rig.state.cards[1].shapingProblems.count == 1)
    }

    @Test func openPickerReusesCachedAnalysisWithoutReplanning() throws {
        let rig = try RecipeTestRig()
        defer { rig.cleanup() }
        let faces = try RecipeTestFaces.basic()
        rig.load(Array(faces.prefix(2)), catalog: faces, sample: "abc 漢 →Ω")
        let model = rig.model
        let fullPlansBefore = model.fullPlanCount
        let plannerCalls = AtomicCounter()

        Planner.$planObserver.withValue({ plannerCalls.increment() }) {
            model.openPicker(.init(languageID: "any"))
        }
        defer { model.cancelPicker() }

        let suggested = model.picker.rows.compactMap { row -> FaceRecord? in
            row.id.section == .suggested ? row.familyRow?.face : nil
        }
        let expected = model.recipe.suggestions(
            for: .any, in: model.faceCatalog, limit: 3,
            preferences: PlatformPreferences([.any: []]).appending(.macOS))
        #expect(plannerCalls.count == 0)
        #expect(model.fullPlanCount == fullPlansBefore)
        #expect(suggested == expected)
        #expect(suggested.map(\.family) == ["Fixture C"])
    }
}
