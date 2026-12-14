import AppKit
import CoreText
import FPCore
import FPMacServices
import Testing

@testable import FPAppUI

@MainActor struct PreviewConfigurationTests {
    @Test func trialOverridesTheMixUntilCleared() throws {
        let rig = try ShellRig(), m = AppModel(services: rig.services), a = ShellFaces.make(text: "ab"),
            b = ShellFaces.make("B", path: "/B", text: "漢")
        m.edit { $0.add(a) }; m.trial = PreviewTrial(mix: Mix(fonts: [.init(face: a), .init(face: b)]), banner: "try")
        #expect(m.previewConfiguration.source(of: "漢") == 1)
        m.edit { $0.remove(a.key) }; #expect(m.previewConfiguration.source(of: "漢") == 1)
        m.trial = nil; #expect(m.previewConfiguration.mode == .empty)
    }
    @Test func builtFontUntilTheRecipeChanges() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b])
        m.builtFont = BuiltFontPreview(
            url: URL(fileURLWithPath: f.a.path), displayName: f.a.displayName, spec: m.recipe.forgeSpec())
        #expect(m.previewConfiguration.isBuilt && m.previewConfiguration.source(of: "漢") == nil)
        let e = PreviewTextEditor.makeEditor(model: m)
        #expect((0..<4).allSatisfy { previewURL(previewFont(e.textView, at: $0))?.path == f.a.path })
        m.trial = PreviewTrial(mix: m.recipe.mix(), banner: "try");
        #expect(!m.previewConfiguration.isBuilt && m.previewConfiguration.source(of: "漢") == 1)
        m.trial = nil; m.recipe.setSampleText("abc"); #expect(m.previewConfiguration.isBuilt)
        m.edit { $0.setAdjustments(for: f.b.key, weight: nil, scale: 0.8) }
        #expect(!m.previewConfiguration.isBuilt && m.builtFont?.isStale(for: m.recipe) == true)
        let staleURL = f.root.appending(path: "missing.ttf")
        m.builtFont = BuiltFontPreview(url: staleURL, displayName: "missing", spec: m.recipe.forgeSpec())
        #expect(!m.previewConfiguration.isBuilt)
    }
    @Test func transientBuiltLoadFailureRetriesAtTheDeadlineWithoutAFileChange() throws {
        let f = try PreviewFixtureFonts()
        let clock = ManualClock()
        let spy = CountingFontRenderer(failFirstBuiltLoad: true)
        let m = f.model([f.a], text: "abc", renderer: spy, clock: clock)
        defer { m.prepareForTermination() }
        m.builtFont = .init(url: URL(fileURLWithPath: f.a.path), displayName: "Built", spec: m.recipe.forgeSpec())
        #expect(!m.previewConfiguration.isBuilt)
        clock.advance(by: .milliseconds(999))
        #expect(!m.previewConfiguration.isBuilt)
        #expect(spy.builtFontCalls == 1)

        clock.advance(by: .milliseconds(1))
        #expect(m.previewConfiguration.isBuilt)
        #expect(spy.builtFontCalls == 2)
        clock.advance(by: .seconds(2))
        #expect(m.previewConfiguration.isBuilt)
        #expect(spy.builtFontCalls == 2)
    }
    @Test func previewModeHasSameRoutingComparesMixAndTrialRouting() {
        let a = ShellFaces.make("A", path: "/A", text: "ab")
        let b = ShellFaces.make("B", path: "/B", text: "漢")
        let baseMix = Mix(fonts: [.init(face: a), .init(face: b)], rules: [.han: 1], baseIndex: 0)
        let styledMix = Mix(
            fonts: [.init(face: a, weight: 700, scale: 1.25), .init(face: b, weight: 500, scale: 0.9)],
            rules: [.han: 1], baseIndex: 1)
        let reorderedMix = Mix(fonts: [.init(face: b), .init(face: a)], rules: [.han: 1], baseIndex: 0)

        #expect(PreviewMode.empty.hasSameRouting(as: .empty))
        #expect(PreviewMode.mix(baseMix).hasSameRouting(as: .mix(styledMix)))
        #expect(!PreviewMode.mix(baseMix).hasSameRouting(as: .mix(reorderedMix)))
        #expect(
            PreviewMode.trial(.init(mix: baseMix, banner: "one")).hasSameRouting(
                as: .trial(.init(mix: styledMix, banner: "two"))))
        #expect(
            !PreviewMode.trial(.init(mix: baseMix, banner: "one")).hasSameRouting(
                as: .trial(.init(mix: reorderedMix, banner: "one"))))
        #expect(!PreviewMode.mix(baseMix).hasSameRouting(as: .trial(.init(mix: baseMix, banner: "one"))))

        let builtA = BuiltFontPreview(url: URL(fileURLWithPath: "/A"), displayName: "A", spec: Recipe().forgeSpec())
        let builtB = BuiltFontPreview(url: URL(fileURLWithPath: "/B"), displayName: "B", spec: Recipe().forgeSpec())
        let cov = CharacterSet(charactersIn: "ab")
        #expect(PreviewMode.built(builtA, coverage: cov).hasSameRouting(as: .built(builtA, coverage: cov)))
        #expect(!PreviewMode.built(builtA, coverage: cov).hasSameRouting(as: .built(builtB, coverage: cov)))
    }
}
