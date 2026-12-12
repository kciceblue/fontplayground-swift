import Foundation
import Testing

@testable import FPCore

struct PlatformPreferenceTests {
    @Test("CATALOG-11: platform defaults win equal coverage") func catalog11PlatformDefaultWinsCoverageTies() {
        let catalog = FaceCatalog([
            SmartFaces.chinese("Lantinghei SC", glyphs: 30001), SmartFaces.chinese("BiauKai", glyphs: 31001),
            SmartFaces.chinese("PingFang SC", glyphs: 40001),
        ])
        var recipe = Recipe(); recipe.add(TestFaces.a); recipe.setSampleText("你好，世界！欢迎使用字体游乐场。")
        #expect(recipe.suggestions(for: .chineseSimplified, in: catalog).first?.family == "PingFang SC")
        #expect(
            recipe.suggestions(for: .chineseSimplified, in: catalog, preferences: .none).map(\.family) == [
                "Lantinghei SC", "BiauKai", "PingFang SC",
            ])
    }

    @Test("CATALOG-11: missing-character coverage outranks preference") func catalog11CoverageStillDominatesPreference()
    {
        let missing = CodepointSet(ranges: [0x9000...0x900B])
        var ping = SmartFaces.chinese("PingFang SC"), other = SmartFaces.chinese("Other")
        ping.coverage = ping.coverage.union(CodepointSet(ranges: [0x9000...0x9009]))
        other.coverage = other.coverage.union(missing)
        #expect(
            Suggestions.suggestMaterials(
                missing: missing, candidates: [ping, other], main: nil,
                preferred: PlatformPreferences.macOS.entries(for: [.chineseSimplified])) == [other, ping])
    }

    @Test func macOSTableMatchesSpec() {
        let expected: [LanguageID: [String]] = [
            .chineseSimplified: ["PingFang SC"], .chineseTraditional: ["PingFang TC", "PingFang HK"],
            .japanese: ["Hiragino Sans"], .korean: ["Apple SD Gothic Neo"],
            .arabic: ["Geeza Pro", "Damascus", "Noto Nastaliq Urdu", "Arial", "Times New Roman", "Tahoma"],
            .indic: ["Kohinoor Devanagari", "ITF Devanagari", "Devanagari Sangam MN", "Shree Devanagari 714"],
            .southeastAsian: ["Thonburi", "Sukhumvit Set", "Tahoma"],
            .hebrew: ["Arial Hebrew", "Arial", "Times New Roman", "Tahoma"],
            .latin: ["Helvetica Neue"], .greek: ["Helvetica Neue"], .cyrillic: ["Helvetica Neue"],
        ]
        for language in LanguageID.allCases {
            #expect(
                PlatformPreferences.macOS.entries(for: [language])
                    == (expected[language] ?? []).map(PlatformPreferences.Entry.family))
        }
        #expect(PlatformPreferences.macOS.entries(for: [.latin, .greek, .cyrillic]) == [.family("Helvetica Neue")])
        #expect(PlatformPreferences.none.entries(for: LanguageID.allCases).isEmpty)
    }

    @Test func postscriptEntriesAndAppending() {
        let preferences = PlatformPreferences([.chineseSimplified: [.postscriptName("PingFangSC-Regular")]]).appending(
            .macOS)
        let entries = preferences.entries(for: [.chineseSimplified])
        #expect(entries == [.postscriptName("PingFangSC-Regular"), .family("PingFang SC")])
        var regular = SmartFaces.chinese("PingFang SC"); regular.postscriptName = "PingFangSC-Regular"
        #expect(PlatformPreferences.rank(of: regular, in: entries) == 0)
        #expect(PlatformPreferences.rank(of: SmartFaces.chinese("PingFang SC"), in: entries) == 1)
        #expect(PlatformPreferences.rank(of: SmartFaces.chinese("Songti SC"), in: entries) == Int.max)
        #expect(preferences.appending(preferences) == preferences)
    }

    @Test func rankLookupMatchesLinearRankWithDuplicatesAndMixedEntries() {
        let entries: [PlatformPreferences.Entry] = [
            .postscriptName("Alpha-Regular"),
            .family("Beta"),
            .postscriptName("Beta-Regular"),
            .family("Alpha"),
            .postscriptName("Alpha-Regular"),
            .family("Beta"),
            .postscriptName("Gamma-Regular"),
        ]
        let lookup = PlatformPreferences.RankLookup(entries)

        var alphaPostscriptFirst = SmartFaces.chinese("Alpha")
        alphaPostscriptFirst.postscriptName = "Alpha-Regular"
        var alphaFamilyOnly = SmartFaces.chinese("Alpha")
        alphaFamilyOnly.postscriptName = "Alpha-Bold"
        var betaFamilyFirst = SmartFaces.chinese("Beta")
        betaFamilyFirst.postscriptName = "Beta-Regular"
        var betaNilPostscript = SmartFaces.chinese("Beta")
        betaNilPostscript.postscriptName = nil
        var gammaPostscriptOnly = SmartFaces.chinese("Gamma")
        gammaPostscriptOnly.postscriptName = "Gamma-Regular"
        var unmatched = SmartFaces.chinese("Delta")
        unmatched.postscriptName = nil

        let faces = [
            alphaPostscriptFirst, alphaFamilyOnly, betaFamilyFirst, betaNilPostscript, gammaPostscriptOnly, unmatched,
        ]
        for face in faces {
            #expect(lookup.rank(of: face) == PlatformPreferences.rank(of: face, in: entries))
        }
        #expect(lookup.rank(of: alphaPostscriptFirst) == 0)
        #expect(lookup.rank(of: betaFamilyFirst) == 1)
        #expect(lookup.rank(of: betaNilPostscript) == 1)
        #expect(lookup.rank(of: alphaFamilyOnly) == 3)
        #expect(lookup.rank(of: gammaPostscriptOnly) == 6)
        #expect(lookup.rank(of: unmatched) == Int.max)
    }

    @Test func suggestMaterialsPreservesExactOrderAcrossMixedPreferencesAndLimits() {
        let missing = cps("x")
        var f0 = fakeFace(missing, path: "f0.ttf", family: "UnrankedFirst", glyphCount: 100)
        f0.postscriptName = "UnrankedFirst-Regular"
        var f1 = fakeFace(missing, path: "f1.ttf", family: "Beta", glyphCount: 100)
        f1.postscriptName = "Beta-Regular"
        var f2 = fakeFace(missing, path: "f2.ttf", family: "Alpha", glyphCount: 100)
        f2.postscriptName = "Alpha-Regular"
        var f3 = fakeFace(missing, path: "f3.ttf", family: "UnrankedSecond", glyphCount: 100)
        f3.postscriptName = "UnrankedSecond-Regular"
        var f4 = fakeFace(missing, path: "f4.ttf", family: "Gamma", glyphCount: 100)
        f4.postscriptName = "Gamma-Regular"

        let entries: [PlatformPreferences.Entry] = [
            .postscriptName("Alpha-Regular"),
            .family("Beta"),
            .postscriptName("Beta-Regular"),
            .family("Alpha"),
            .family("Gamma"),
            .family("Beta"),
        ]
        let expected = [f2, f1, f4, f0, f3]
        for limit in [1, 2, 3, 4, 5, 8] {
            let got = Suggestions.suggestMaterials(
                missing: missing, candidates: [f0, f1, f2, f3, f4], main: nil, limit: limit, preferred: entries)
            #expect(got == Array(expected.prefix(limit)))
        }
    }
}
