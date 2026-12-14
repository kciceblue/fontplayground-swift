import FPCore
import Foundation
import Testing

struct IncrementalAnalysisTests {
    let a = TestFaces.a, b = TestFaces.b, c = TestFaces.c

    private func assertIncrementalMatchesFull(
        from old: Recipe, oldAnalysis: RecipeAnalysis, to updated: Recipe,
        expectedStage: RecipeAnalysisStage
    ) -> RecipeAnalysis {
        #expect(updated.analysisStage(from: old) == expectedStage)
        let incremental = updated.analyze(reusing: oldAnalysis, from: old)
        let full = updated.analyze()
        #expect(incremental == full)
        return incremental
    }

    @Test func incrementalMatchesFullAcrossAllMutationKinds() {
        let empty = Recipe()
        var current = empty
        var analysis = current.analyze()

        // Unchanged recipe reuses previous analysis.
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: current, expectedStage: .unchanged)

        // Empty recipe sampleText change.
        var next = current
        next.setSampleText("Hello 你好 مرحبا")
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .sampleTextOnly)
        current = next

        // Add materials -> full analysis.
        next.add(a)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .full)
        current = next

        next.add(b)
        next.add(c)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .full)
        current = next

        // Sample text edit -> sampleTextOnly.
        next.setSampleText("abc1, 漢，Ω→ missing: あ")
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .sampleTextOnly)
        current = next

        // Material weight and scale adjustments (valid and invalid) -> adjustmentsOrNames.
        next.setAdjustments(for: b.key, weight: 600, scale: 1.15)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .adjustmentsOrNames)
        current = next

        next.setAdjustments(for: b.key, weight: 1200, scale: 25)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .adjustmentsOrNames)
        current = next

        next.setAdjustments(for: b.key, weight: nil, scale: nil)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .adjustmentsOrNames)
        current = next

        // Default weight and scale adjustments -> adjustmentsOrNames.
        next.setDefaults(weight: 500, scale: 1.05)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .adjustmentsOrNames)
        current = next

        next.setDefaults(weight: 0, scale: 0.05)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .adjustmentsOrNames)
        current = next

        next.setDefaults(weight: nil, scale: 1)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .adjustmentsOrNames)
        current = next

        // Family and style name edits (valid and invalid) -> adjustmentsOrNames.
        next.setFamily(".Hidden")
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .adjustmentsOrNames)
        current = next

        next.setFamily("Custom Mix")
        next.setStyle("")
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .adjustmentsOrNames)
        current = next

        next.setStyle("Medium")
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .adjustmentsOrNames)
        current = next

        // Pin change -> full analysis.
        next.setPin(.latin, to: b.key)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .full)
        current = next

        // Base key change (affects baseUPM for scaleTooLarge) -> full analysis.
        next.setAdjustments(for: a.key, weight: nil, scale: 9)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .adjustmentsOrNames)
        current = next

        next.setBase(c.key)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .full)
        current = next

        // Reorder, availability change, replace, remove, reset -> full analysis.
        next.move(b.key, to: 0)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .full)
        current = next

        _ = next.refreshFileAvailability(using: FakeFileSystem(files: [b.path, c.path]))
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .full)
        current = next

        let replacement = fakeFace(cps("abcXYZ"), path: "/fixtures/D.ttf", family: "Fixture D")
        next.replace(a.key, with: replacement)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .full)
        current = next

        next.remove(c.key)
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .full)
        current = next

        next.reset()
        _ = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: next, expectedStage: .full)
    }

    @Test func incrementalPreservesCannotShapeProblemsAcrossAdjustmentsAndTyping() {
        let arabic = CodepointSet(ranges: [0x627...0x64A])
        let geeza = fakeFace(
            cps("ab").union(arabic), path: "/fixtures/geeza.ttc", family: "Geeza Pro",
            unshaped: arabic, shapesGroups: [], aat: .init(morx: true))
        var current = Recipe()
        current.add(a)
        current.add(geeza, for: .arabic)
        current.setSampleText("Hello مرحبا")
        var analysis = current.analyze()
        #expect(analysis.problems == [.cannotShape(index: 1, group: .arabic)])

        var typed = current
        typed.setSampleText("Hello مرحبا!")
        analysis = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: typed, expectedStage: .sampleTextOnly)
        current = typed

        var adjusted = current
        adjusted.setAdjustments(for: geeza.key, weight: 600, scale: 1.1)
        _ = assertIncrementalMatchesFull(
            from: current, oldAnalysis: analysis, to: adjusted, expectedStage: .adjustmentsOrNames)
    }

    @Test func adjustmentsOrNamesReusesOrRecomputesMissingCharactersBasedOnSampleText() {
        let precomposed = fakeFace(cps("a\u{E9}"), path: "/fixtures/precomposed.ttf", family: "Precomposed")
        var current = Recipe()
        current.add(precomposed)
        current.setSampleText("a\u{E9}漢")
        let initial = current.analyze()
        #expect(initial.missingSampleCharacters.map(String.init) == ["漢"])

        // Unchanged sampleText in .adjustmentsOrNames reuses previous.missingSampleCharacters.
        var adjustedOnly = current
        adjustedOnly.setAdjustments(for: precomposed.key, weight: 700, scale: 1.1)
        let reused = assertIncrementalMatchesFull(
            from: current, oldAnalysis: initial, to: adjustedOnly, expectedStage: .adjustmentsOrNames)
        #expect(reused.missingSampleCharacters == initial.missingSampleCharacters)

        // Changing sampleText (even to a canonically equivalent string with different scalars) in the same
        // .adjustmentsOrNames edit must recompute missingSampleCharacters.
        var adjustedWithSampleChange = current
        adjustedWithSampleChange.setAdjustments(for: precomposed.key, weight: 600, scale: 0.9)
        adjustedWithSampleChange.setSampleText("ae\u{301}漢")
        let recomputed = assertIncrementalMatchesFull(
            from: current, oldAnalysis: initial, to: adjustedWithSampleChange, expectedStage: .adjustmentsOrNames)
        #expect(recomputed.missingSampleCharacters.map(\.value) == [0x65, 0x301, 0x6F22])
    }

    @Test func incrementalAnalysisReducesKeystrokeAndAdjustmentLatency() {
        let faces = PlannerBenchmarks.coverages.enumerated().map {
            fakeFace($0.element, path: "/bench/\($0.offset).ttf", family: "Bench \($0.offset)")
        }
        var base = recipe(faces)
        base.setSampleText(String(repeating: "abc漢かな한글 ", count: 60))
        let baseAnalysis = base.analyze()

        var typed = base
        typed.setSampleText(base.sampleText + "x")

        var adjusted = base
        adjusted.setAdjustments(for: faces[1].key, weight: 600, scale: 1.1)

        #expect(typed.analyze(reusing: baseAnalysis, from: base) == typed.analyze())
        #expect(adjusted.analyze(reusing: baseAnalysis, from: base) == adjusted.analyze())

        let fullTyping = PlannerBenchmarks.medianSeconds { _ = typed.analyze() }
        let incTyping = PlannerBenchmarks.medianSeconds { _ = typed.analyze(reusing: baseAnalysis, from: base) }
        let fullAdjust = PlannerBenchmarks.medianSeconds { _ = adjusted.analyze() }
        let incAdjust = PlannerBenchmarks.medianSeconds { _ = adjusted.analyze(reusing: baseAnalysis, from: base) }

        print(
            "FPCore 4-material analysis medians: "
                + "typing full=\(fullTyping * 1000)ms incremental=\(incTyping * 1000)ms; "
                + "adjust full=\(fullAdjust * 1000)ms incremental=\(incAdjust * 1000)ms"
        )
        #expect(incTyping < fullTyping)
        #expect(incAdjust < fullAdjust)
    }
}
