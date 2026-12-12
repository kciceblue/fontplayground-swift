import FPCore
import Foundation
import Testing

struct RecipeSuggestionTests {
    @Test func suggestionsFollowMissingCharacters() {
        var recipe = Recipe(); recipe.setSampleText("a b漢 →→Ω"); recipe.add(TestFaces.a)
        #expect(recipe.suggestions(in: FaceCatalog([]), preferences: .none).isEmpty)
        let catalog = FaceCatalog(TestFaces.all)
        #expect(recipe.suggestions(in: catalog, preferences: .none).map(\.family) == ["Fixture C", "Fixture B"])
        #expect(recipe.suggestions(in: catalog, limit: 1, preferences: .none).map(\.family) == ["Fixture C"])
        recipe.add(TestFaces.c)
        #expect(recipe.suggestions(in: catalog, preferences: .none).map(\.family) == ["Fixture B"])
        recipe.add(TestFaces.b)
        #expect(recipe.suggestions(in: catalog, preferences: .none).isEmpty)
        #expect(Recipe().glyphsNeeded() == 0)
    }

    @Test func suggestionsPassTheGlyphsAlreadyNeeded() {
        var main = TestFaces.a, big = TestFaces.c
        main.glyphCount = 57535; big.glyphCount = 10000
        let sym = fakeFace(cps("→"), path: "sym.ttf", family: "Sym")
        var recipe = Recipe(); recipe.setSampleText("a b漢 →→Ω"); recipe.add(main)
        let catalog = FaceCatalog([main, TestFaces.b, big, sym])
        #expect(recipe.glyphsNeeded() == 57535)
        #expect(recipe.suggestions(in: catalog, preferences: .none).map(\.family) == ["Fixture C", "Sym", "Fixture B"])
        recipe.add(TestFaces.b)
        #expect(recipe.glyphsNeeded() == 57537)
        #expect(recipe.suggestions(in: catalog, preferences: .none).map(\.family) == ["Sym", "Fixture C"])
    }

    @Test func suggestionsForALanguageOnlyOfferFontsThatDrawItWell() {
        let good = fakeFace(SmartFaces.han.union(cps("们这说国门来")), path: "good.ttf", family: "Good")
        let poor = fakeFace(CodepointSet(ranges: [0x4E00...UInt32(0x4E00 + 3009)]), path: "poor.ttf", family: "Poor")
        let catalog = FaceCatalog(TestFaces.all + [good, poor])
        var recipe = Recipe(); recipe.add(TestFaces.a); recipe.setSampleText("abc 一丁")
        #expect(recipe.suggestions(for: .chineseSimplified, in: catalog, preferences: .none).map(\.family) == ["Good"])
        #expect(Set(recipe.suggestions(for: .any, in: catalog, preferences: .none).map(\.family)) == ["Good", "Poor"])
        #expect(recipe.suggestions(for: .latin, in: catalog, preferences: .none).isEmpty)
    }

    private final class PlanCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    @Test func cachedAnalysisMatchesUncachedAndSkipsPlanning() {
        var main = TestFaces.a, big = TestFaces.c
        main.glyphCount = 57535; big.glyphCount = 10000
        let sym = fakeFace(cps("→"), path: "sym.ttf", family: "Sym")
        let catalog = FaceCatalog([main, TestFaces.b, big, sym])

        var single = Recipe(); single.setSampleText("a b漢 →→Ω"); single.add(main)
        let singlePlans = PlanCounter()
        let singleGlyphs = Planner.$planObserver.withValue({ singlePlans.increment() }) {
            single.glyphsNeeded()
        }
        #expect(singleGlyphs == 57535)
        #expect(singlePlans.count == 0)

        let singleAnalysis = single.analyze()
        let singleSuggested = Planner.$planObserver.withValue({ singlePlans.increment() }) {
            (
                single.suggestions(in: catalog, preferences: .none),
                single.suggestions(in: catalog, preferences: .none, analysis: singleAnalysis),
                single.suggestions(for: .any, in: catalog, preferences: .none),
                single.suggestions(for: .any, in: catalog, preferences: .none, analysis: singleAnalysis)
            )
        }
        #expect(singlePlans.count == 0)
        #expect(singleSuggested.0 == singleSuggested.1)
        #expect(singleSuggested.2 == singleSuggested.3)

        var multi = single; multi.add(TestFaces.b)
        let expectedGeneral = multi.suggestions(in: catalog, preferences: .none)
        let expectedAny = multi.suggestions(for: .any, in: catalog, preferences: .none)
        let multiAnalysis = multi.analyze()

        let cachedPlans = PlanCounter()
        let cached = Planner.$planObserver.withValue({ cachedPlans.increment() }) {
            (
                multi.suggestions(in: catalog, preferences: .none, analysis: multiAnalysis),
                multi.suggestions(for: .any, in: catalog, preferences: .none, analysis: multiAnalysis)
            )
        }
        #expect(cachedPlans.count == 0)
        #expect(cached.0 == expectedGeneral)
        #expect(cached.1 == expectedAny)

        let uncachedPlans = PlanCounter()
        _ = Planner.$planObserver.withValue({ uncachedPlans.increment() }) {
            multi.suggestions(in: catalog, preferences: .none)
        }
        #expect(uncachedPlans.count == 1)
    }

    @Test func staleAnalysisAfterAddingReplacingOrEditingRecomputesSuggestions() {
        let catalog = FaceCatalog(TestFaces.all)
        var recipe = Recipe()
        recipe.setSampleText("a b漢 →→Ω")
        recipe.add(TestFaces.a)
        let single = recipe.analyze()
        recipe.add(TestFaces.b)
        #expect(recipe.suggestions(in: catalog, analysis: single) == recipe.suggestions(in: catalog))
        let pair = recipe.analyze()
        recipe.replace(TestFaces.b.key, with: TestFaces.c)
        #expect(
            recipe.suggestions(for: .any, in: catalog, analysis: pair)
                == recipe.suggestions(for: .any, in: catalog))
        let beforeEdit = recipe.analyze()
        recipe.setSampleText("a")
        #expect(recipe.suggestions(in: catalog, analysis: beforeEdit).isEmpty)
    }

    @Test func canonicalSpellingChangeInvalidatesMissingCharactersAndCachedSuggestions() {
        let composedFace = fakeFace(cps("\u{e9}"), path: "composed.ttf", family: "Composed")
        let decomposedFace = fakeFace(cps("e\u{301}"), path: "decomposed.ttf", family: "Decomposed")
        let catalog = FaceCatalog([composedFace, decomposedFace])
        func makeRecipe(_ sample: String) -> Recipe {
            var recipe = Recipe()
            recipe.add(composedFace)
            recipe.setSampleText(sample)
            return recipe
        }
        let first = makeRecipe("\u{e9}"), second = makeRecipe("e\u{301}")
        let old = first.analyze(), fresh = second.analyze()
        #expect(first.sampleText == second.sampleText)
        #expect(old.missingSampleCharacters.isEmpty && !fresh.missingSampleCharacters.isEmpty)
        #expect(second.analysisStage(from: first) == .sampleTextOnly)
        #expect(second.analyze(reusing: old, from: first) == fresh)
        let expected = second.suggestions(in: catalog)
        #expect(expected == [decomposedFace])
        #expect(second.suggestions(in: catalog, analysis: old) == expected)
        #expect(first.suggestions(in: catalog, analysis: fresh).isEmpty)
    }

    @Test func incrementalAnalysisRejectsMismatchedPreviousSnapshot() {
        var recipe = Recipe()
        recipe.add(TestFaces.a)
        let stale = recipe.analyze()
        recipe.add(TestFaces.b)
        let old = recipe
        let catalog = FaceCatalog(TestFaces.all)
        recipe.setSampleText("a b漢 →→Ω")
        let updated = recipe.analyze(reusing: stale, from: old)
        #expect(updated == recipe.analyze())
        #expect(recipe.suggestions(in: catalog, analysis: updated) == recipe.suggestions(in: catalog))
        recipe = old
        recipe.setFamily("Another family")
        #expect(recipe.analyze(reusing: stale, from: old) == recipe.analyze())
        #expect(old.analyze(reusing: stale, from: old) == old.analyze())
    }

    @Test func emptyMissingAndZeroLimitExitBeforePlanning() {
        let catalog = FaceCatalog(TestFaces.all)
        var complete = Recipe(); complete.setSampleText("a b漢 →→Ω")
        complete.add(TestFaces.a); complete.add(TestFaces.b); complete.add(TestFaces.c)
        let completePlans = PlanCounter()
        let completeResults = Planner.$planObserver.withValue({ completePlans.increment() }) {
            (
                complete.suggestions(in: catalog, preferences: .none),
                complete.suggestions(for: .chineseSimplified, in: catalog, preferences: .none)
            )
        }
        #expect(completeResults.0.isEmpty)
        #expect(completeResults.1.isEmpty)
        #expect(completePlans.count == 0)

        var incomplete = Recipe(); incomplete.setSampleText("a b漢 →→Ω")
        incomplete.add(TestFaces.a); incomplete.add(TestFaces.b)
        let zeroLimitPlans = PlanCounter()
        let zeroLimitResults = Planner.$planObserver.withValue({ zeroLimitPlans.increment() }) {
            (
                incomplete.suggestions(in: catalog, limit: 0, preferences: .none),
                incomplete.suggestions(for: .any, in: catalog, limit: 0, preferences: .none)
            )
        }
        #expect(zeroLimitResults.0.isEmpty)
        #expect(zeroLimitResults.1.isEmpty)
        #expect(zeroLimitPlans.count == 0)
    }
}
