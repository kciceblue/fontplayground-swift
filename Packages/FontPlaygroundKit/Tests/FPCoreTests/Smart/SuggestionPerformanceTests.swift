import FPCore
import Foundation
import Testing

extension SuggestionTests {
    @Test func suggestionsOverLargeCatalogAreFast() {
        let latin = PlannerBenchmarks.fragmented(.latin, count: 1000, pieces: 60)
        let required = cps(Languages.language(.chineseSimplified).markers + Samples.defaultSample)
            .intersection(ScriptGroup.codepoints(of: .han))
        var ranges = required.ranges
        // Keep exactly 1,500 disjoint ranges, including the language's markers and the sample's Han.
        outer: for block in ScriptGroup.codepoints(of: .han).ranges {
            var cursor = block.lowerBound
            while cursor + 19 <= block.upperBound {
                let piece = cursor...(cursor + 19)
                let surrounding = CodepointSet(ranges: [(cursor - 1)...(cursor + 20)])
                if required.intersection(surrounding).isEmpty { ranges.append(piece) }
                if ranges.count == 1500 { break outer }
                cursor += 21
            }
        }
        let cjk = CodepointSet(ranges: ranges), arabic = CodepointSet(ranges: [0x600...0x6FF])
        var faces = (0..<880).map { fakeFace(latin, path: "latin-\($0).ttf", family: "Latin \($0)") }
        faces += (0..<100).map { fakeFace(cjk, path: "cjk-\($0).ttf", family: "CJK \($0)") }
        faces += (0..<20).map { fakeFace(arabic, path: "arabic-\($0).ttf", family: "Arabic \($0)") }
        #expect(faces.count == 1000)
        #expect(faces.prefix(880).allSatisfy { $0.coverage.ranges.count == 60 })
        #expect(
            faces[880..<980].allSatisfy {
                $0.coverage.ranges.count == 1500 && Languages.coversWell($0, Languages.language(.chineseSimplified))
            })
        let catalog = FaceCatalog(faces)
        var recipe = Recipe(); recipe.add(faces[0])
        #expect(recipe.sampleText == Samples.defaultSample)
        var counts: [Int] = []
        let general = PlannerBenchmarks.medianSeconds { counts.append(recipe.suggestions(in: catalog).count) }
        #expect(counts == Array(repeating: 3, count: 10))
        counts = []
        let chinese = PlannerBenchmarks.medianSeconds {
            counts.append(recipe.suggestions(for: .chineseSimplified, in: catalog).count)
        }
        #expect(counts == Array(repeating: 3, count: 10))
        print(
            "1,000-face suggestions medians: general \(general * 1000) ms; Chinese \(chinese * 1000) ms (100 ms each)")
        #expect(general <= 0.100)
        #expect(chinese <= 0.100)
    }

    @Test func cachedAnalysisZeroMissingAndIndicShapingBenchmarksAreFast() {
        let coverages = PlannerBenchmarks.coverages
        let mainFace = fakeFace(coverages[0].union(cps("abc")), path: "main-latin.ttf", family: "Main Latin")
        let cjkFace = fakeFace(coverages[1], path: "main-han.ttf", family: "Main Han")
        let kanaFace = fakeFace(coverages[2], path: "main-kana.ttf", family: "Main Kana")
        let arabic = CodepointSet(ranges: [0x600...0x6FF])
        var faces = (0..<880).map { fakeFace(coverages[0], path: "bench-latin-\($0).ttf", family: "Bench Latin \($0)") }
        faces += (0..<100).map { fakeFace(coverages[1], path: "bench-cjk-\($0).ttf", family: "Bench CJK \($0)") }
        faces += (0..<20).map { fakeFace(arabic, path: "bench-ar-\($0).ttf", family: "Bench Arabic \($0)") }
        let catalog = FaceCatalog(faces)

        var multi = Recipe()
        multi.add(mainFace); multi.add(cjkFace); multi.add(kanaFace)
        multi.setSampleText(Samples.defaultSample + " العربية")
        let analysis = multi.analyze()

        let expectedGeneral = multi.suggestions(in: catalog)
        let expectedAny = multi.suggestions(for: .any, in: catalog)
        #expect(expectedGeneral.count == 3)
        #expect(expectedAny.count == 3)
        var cachedGeneralCount = 0
        let cachedGeneral = PlannerBenchmarks.medianSeconds {
            cachedGeneralCount = multi.suggestions(in: catalog, analysis: analysis).count
        }
        var cachedAnyCount = 0
        let cachedAny = PlannerBenchmarks.medianSeconds {
            cachedAnyCount = multi.suggestions(for: .any, in: catalog, analysis: analysis).count
        }
        #expect(cachedGeneralCount == expectedGeneral.count)
        #expect(cachedAnyCount == expectedAny.count)

        var complete = multi
        complete.setSampleText("abc")
        let completeAnalysis = complete.analyze()
        var emptyCounts: [Int] = []
        let zeroMissingUncached = PlannerBenchmarks.medianSeconds {
            emptyCounts.append(complete.suggestions(for: .chineseSimplified, in: catalog).count)
        }
        let zeroMissingCached = PlannerBenchmarks.medianSeconds {
            emptyCounts.append(
                complete.suggestions(for: .chineseSimplified, in: catalog, analysis: completeAnalysis).count)
        }
        #expect(emptyCounts == Array(repeating: 0, count: 20))

        let indicCoverage = PlannerBenchmarks.fragmented(.indic, count: 120, pieces: 4)
        var indicFaces = (0..<500).map {
            fakeFace(
                indicCoverage, path: "indic-\($0).ttf", family: "Indic Family \($0)",
                postscriptName: "IndicFamily-\($0)", shapesGroups: [.indic])
        }
        indicFaces[450] = fakeFace(
            indicCoverage, path: "indic-kohinoor.ttf", family: "Kohinoor Devanagari",
            postscriptName: "KohinoorDevanagari-Regular", shapesGroups: [.indic])
        indicFaces[475] = fakeFace(
            indicCoverage, path: "indic-sangam.ttf", family: "Devanagari Sangam MN",
            postscriptName: "DevanagariSangamMN", shapesGroups: [.indic])
        let indicCatalog = FaceCatalog(indicFaces)
        var indicResults: [FaceRecord] = []
        let indicMedian = PlannerBenchmarks.medianSeconds {
            indicResults = Suggestions.shapingAlternatives(for: .indic, near: nil, in: indicCatalog, limit: 3)
        }
        #expect(indicResults.count == 3)
        #expect(indicResults.first?.family == "Kohinoor Devanagari")

        print(
            "Cached suggestions medians: general \(cachedGeneral * 1000) ms, any \(cachedAny * 1000) ms; "
                + "zero-missing: uncached \(zeroMissingUncached * 1000) ms, cached \(zeroMissingCached * 1000) ms; "
                + "500-face Indic shaping alternatives (56 prefs): \(indicMedian * 1000) ms"
        )
        #expect(cachedGeneral <= 0.100)
        #expect(cachedAny <= 0.100)
        #expect(zeroMissingUncached <= 0.050)
        #expect(zeroMissingCached <= 0.050)
        #expect(indicMedian <= 0.100)
    }
}
