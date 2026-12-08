import FPCore
import Foundation
import Testing

@testable import FPAppUI

@Suite(.serialized) @MainActor struct AnalysisPerformanceTests {
    private func milliseconds(_ operation: () -> Void) -> Double {
        let start = ContinuousClock.now
        operation()
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
    }

    private func median(_ times: [Double]) -> Double {
        let sorted = times.sorted()
        return sorted[sorted.count / 2]
    }

    private func syntheticCatalog(count: Int) -> (catalog: [FaceRecord], materials: [FaceRecord]) {
        let latinPoints = Array(UInt32(0x20)...0x7E) + Array(UInt32(0xA0)...0x17F)
        let hanPoints = Array(UInt32(0x4E00)..<0x4E00 + 2600)
        let kanaPoints = Array(UInt32(0x3041)...0x3096) + Array(UInt32(0x30A1)...0x30FA)
        let hangulPoints = Array(UInt32(0xAC00)..<0xAC00 + 1800)

        let latinTemplate = PickerTestFaces.make("Bench Latin", points: latinPoints)
        let hanTemplate = PickerTestFaces.make("Bench Han", points: latinPoints + hanPoints)
        let kanaTemplate = PickerTestFaces.make("Bench Kana", points: kanaPoints + Array(hanPoints.prefix(800)))
        let hangulTemplate = PickerTestFaces.make("Bench Hangul", points: hangulPoints + Array(hanPoints.prefix(400)))

        let templates = [latinTemplate, hanTemplate, kanaTemplate, hangulTemplate]
        var catalog: [FaceRecord] = []
        catalog.reserveCapacity(count)
        for index in 0..<count {
            var face = templates[index % templates.count]
            face.family = String(format: "Bench Family %04d", index / 4)
            face.style = "Weight \(300 + (index % 4) * 100)"
            face.weightClass = 300 + (index % 4) * 100
            face.path = "/bench/catalog/\(index).ttf"
            face.postscriptName = "BenchFamily\(index / 4)-W\(index % 4)"
            catalog.append(face)
        }
        return (catalog, Array(catalog.prefix(4)))
    }

    @Test func keystrokeAndAdjustmentBenchmarkOn2500FacesAnd4Materials() throws {
        let temp = try ShellTempDirectory()
        let (catalog, materials) = syntheticCatalog(count: 2500)
        #expect(catalog.count == 2500 && materials.count == 4)

        let model = AppModel(
            services: .testing(root: temp.url, defaults: temp.defaults, renderer: RecipeTestRenderer()))
        model.catalogFaces = catalog
        model.edit { recipe in
            for face in materials { recipe.add(face) }
            recipe.setSampleText(String(repeating: "Hello 你好 かな 안녕 ", count: 20))
        }
        _ = AdvancedIntents.state(model)

        let catalogBuildsAfterSetup = model.faceCatalogBuildCount
        let fullPlansAfterSetup = model.fullPlanCount
        let inspectorBuildsAfterSetup = model.advancedModelBuildCount

        // Baseline: previous behavior on each keystroke (2x full analyze, FaceCatalog per material,
        // recipe.mix(), and uncached AdvancedModel).
        var baselineTyping: [Double] = []
        for step in 0..<7 {
            let text = model.recipe.sampleText + String(step)
            var copy = model.recipe
            copy.setSampleText(text)
            let sample = milliseconds {
                _ = copy.analyze()
                _ = copy.analyze()
                for material in copy.materials {
                    _ = Smart.familyStyles(of: material.face, in: FaceCatalog(catalog))
                }
                _ = copy.mix()
                _ = AdvancedModel(
                    recipe: copy, showAll: false, isLocked: false, lastReport: nil, lastErrorDetail: nil)
            }
            if step > 0 { baselineTyping.append(sample) }
        }

        // Post-fix: cached FaceCatalog + incremental analysis + memoized AdvancedModel.
        var optimizedTyping: [Double] = []
        for step in 0..<7 {
            let nextText = String(repeating: "Hello 你好 かな 안녕 ", count: 20) + String(step)
            let sample = milliseconds {
                model.recipe.setSampleText(nextText)
                _ = RecipeColumnState.make(
                    recipe: model.recipe, analysis: model.analysis, catalog: model.faceCatalog,
                    isBuilding: model.isBuilding)
                _ = model.previewConfiguration
                _ = AdvancedIntents.state(model)
            }
            if step > 0 { optimizedTyping.append(sample) }
        }

        #expect(model.faceCatalogBuildCount == catalogBuildsAfterSetup)
        #expect(model.fullPlanCount == fullPlansAfterSetup)
        #expect(model.advancedModelBuildCount == inspectorBuildsAfterSetup)

        // Baseline vs post-fix for secondary-material scale/weight adjustments.
        let secondaryKey = materials[1].key
        var baselineAdjust: [Double] = []
        for step in 0..<7 {
            var copy = model.recipe
            copy.setAdjustments(for: secondaryKey, weight: 400 + (step % 3) * 100, scale: 1.0 + Double(step) * 0.05)
            let sample = milliseconds {
                _ = copy.analyze()
                _ = copy.analyze()
                for material in copy.materials {
                    _ = Smart.familyStyles(of: material.face, in: FaceCatalog(catalog))
                }
                _ = copy.mix()
                _ = AdvancedModel(
                    recipe: copy, showAll: false, isLocked: false, lastReport: nil, lastErrorDetail: nil)
            }
            if step > 0 { baselineAdjust.append(sample) }
        }

        var optimizedAdjust: [Double] = []
        for step in 0..<7 {
            let percent = 105 + step * 5
            let sample = milliseconds {
                _ = model.perform(.setSizePercent(secondaryKey, percent))
                _ = RecipeColumnState.make(
                    recipe: model.recipe, analysis: model.analysis, catalog: model.faceCatalog,
                    isBuilding: model.isBuilding)
                _ = model.previewConfiguration
                _ = AdvancedIntents.state(model)
            }
            if step > 0 { optimizedAdjust.append(sample) }
        }

        #expect(model.faceCatalogBuildCount == catalogBuildsAfterSetup)
        #expect(model.fullPlanCount == fullPlansAfterSetup)

        let baseTypeMs = median(baselineTyping)
        let optTypeMs = median(optimizedTyping)
        let baseAdjMs = median(baselineAdjust)
        let optAdjMs = median(optimizedAdjust)
        print(
            "2,500-face / 4-material medians: "
                + "keystroke baseline=\(baseTypeMs)ms post-fix=\(optTypeMs)ms; "
                + "adjustment baseline=\(baseAdjMs)ms post-fix=\(optAdjMs)ms"
        )
        #expect(optTypeMs < baseTypeMs)
        #expect(optAdjMs < baseAdjMs)
    }
}
