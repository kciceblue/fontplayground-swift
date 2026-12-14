import AppKit
import CoreText
import FPCore
import FPMacServices
import Observation
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor struct PreviewPaneTests {
    @Test func sampleSelectionFollowsPresetAndModelText() throws {
        let rig = try ShellRig(), model = AppModel(services: rig.services)
        let initial = PreviewText.sampleSelectionLabel(model.recipe.sampleText)
        #expect(initial == "Mixed (English, Chinese, Japanese)")
        #expect(PreviewText.sampleInputLabels(initial) == [initial, PreviewText.sampleText])
        for preset in Samples.presets {
            model.applySample(id: preset.id)
            let presetLabel = PreviewText.sampleSelectionLabel(model.recipe.sampleText)
            #expect(presetLabel == ModelText.samplePresetLabel(preset.id))
            #expect(PreviewText.sampleInputLabels(presetLabel) == [presetLabel, PreviewText.sampleText])
            model.recipe.setSampleText(preset.text + " edited")
            let customLabel = PreviewText.sampleSelectionLabel(model.recipe.sampleText)
            #expect(customLabel == "Custom Text")
            #expect(PreviewText.sampleInputLabels(customLabel) == [customLabel, PreviewText.sampleText])
            model.recipe.setSampleText(preset.text)
            #expect(PreviewText.sampleSelectionLabel(model.recipe.sampleText) == ModelText.samplePresetLabel(preset.id))
        }
        model.recipe.setSampleText("")
        let emptyLabel = PreviewText.sampleSelectionLabel(model.recipe.sampleText)
        #expect(emptyLabel == "Custom Text")
        #expect(PreviewText.sampleInputLabels(emptyLabel) == ["Custom Text", "Sample Text"])
    }
    func configuration(empty: Bool = false) -> PreviewConfiguration {
        .init(
            mode: empty ? .empty : .mix(Mix(fonts: [.init(face: ShellFaces.make(text: "abc1, "))])), pointSize: 30,
            colourByFont: false)
    }
    @Test func missingNote() {
        let c = configuration()
        #expect(PreviewText.missingNote(c, text: "abc 1,\n​") == nil)
        #expect(PreviewText.missingNote(c, text: "abc 한")?.buttonTitle == "Add a font for Korean…")
        #expect(PreviewText.missingNote(c, text: "abc 한")?.request == PickRequest(languageID: "korean"))
        #expect(PreviewText.missingNote(c, text: "a 가나다라마바사아자차카타파하 가")?.text.contains(" and 2 more") == true)
        #expect(PreviewText.missingNote(c, text: "a漢字한")?.buttonTitle == "Add a font for Chinese…")
        #expect(PreviewText.missingNote(c, text: "aሀ")?.request.languageID == "any")
        #expect(PreviewText.missingNote(c, text: "aሀ")?.buttonTitle == "Find a font…")
        #expect(PreviewText.missingNote(configuration(empty: true), text: "한𠀀") == nil)
    }
    @Test func missingTextWording() {
        #expect(
            PreviewText.missingText(Array("한".unicodeScalars))
                == "“한” isn't in any of your fonts, so it would show as a box.")
        #expect(
            PreviewText.missingText(Array("안녕하".unicodeScalars))
                == "“안”, “녕”, “하” aren't in any of your fonts, so they would show as boxes.")
        let twelve = (0xAC00..<0xAC0C).compactMap(Unicode.Scalar.init)
        #expect(!PreviewText.missingText(twelve).contains("more"))
        #expect(
            PreviewText.missingText(twelve + ["x"]).hasPrefix(
                twelve.map { "“\($0)”" }.joined(separator: ", ") + " and 1 more aren't"))
    }
    @Test func bannerOnlyDuringATrial() throws {
        let rig = try ShellRig(), m = AppModel(services: rig.services), a = ShellFaces.make(text: "a"),
            b = ShellFaces.make("B", path: "/B", text: "漢")
        m.edit {
            $0.add(a); $0.setSampleText("a漢")
        }
        let banner = "Trying Fixture B for Chinese — ↑ ↓ try the next font, Return uses it."
        m.trial = PreviewTrial(mix: Mix(fonts: [.init(face: a), .init(face: b)]), banner: banner)
        #expect(
            m.trial?.banner == banner
                && PreviewText.missingNote(m.previewConfiguration, text: m.recipe.sampleText) == nil)
        m.trial = nil; #expect(PreviewText.missingNote(m.previewConfiguration, text: m.recipe.sampleText) != nil)
    }
    @Test func voiceOverLabels() throws {
        let rig = try ShellRig(), m = AppModel(services: rig.services), e = PreviewTextEditor.makeEditor(model: m)
        #expect(e.textView.accessibilityLabel() == "Preview text")
        #expect(
            PreviewText.sizeAccessibilityLabel == "Preview size"
                && PreviewText.sizeAccessibilityValue(30) == "30 points")
        #expect(PreviewText.builtBadgeAccessibilityLabel == "Showing the built font")
        let sampleTitle = PreviewText.sampleSelectionLabel(m.recipe.sampleText)
        #expect(PreviewText.sampleText == "Sample Text" && sampleTitle == "Mixed (English, Chinese, Japanese)")
        #expect(PreviewText.sampleInputLabels(sampleTitle) == [sampleTitle, "Sample Text"])
    }
    @Test func missingNoteMemoizesAcrossDisplayUpdatesAndInvalidatesOnContentOrLanguageChanges() throws {
        let rig = try ShellRig()
        let model = AppModel(services: rig.services)
        let a = ShellFaces.make(text: "ab")
        let b = ShellFaces.make("B", path: "/B", text: "한")
        model.edit {
            $0.add(a)
            $0.setSampleText("a漢")
        }

        let pane = PreviewPane(model: model)
        _ = pane.body
        let first = model.missingNote()
        #expect(first != nil && model.missingNoteEvalCount == 1)

        for size in [12, 24, 48, 72] {
            model.previewPointSize = size
            _ = pane.body
            #expect(model.missingNote() == first)
        }
        for colour in [true, false, true] {
            model.colourByFont = colour
            _ = pane.body
            #expect(model.missingNote() == first)
        }
        #expect(model.missingNoteEvalCount == 1)

        model.recipe.setSampleText("a한")
        let korean = model.missingNote()
        #expect(korean?.request == PickRequest(languageID: "korean"))
        #expect(model.missingNoteEvalCount == 2)

        model.interfaceLanguage = .simplifiedChinese
        _ = model.missingNote()
        #expect(model.missingNoteEvalCount == 3)

        model.trial = PreviewTrial(mix: Mix(fonts: [.init(face: a), .init(face: b)]), banner: "try")
        #expect(model.missingNote() == nil)
        #expect(model.missingNoteEvalCount == 4)

        // Cached nil result also skips re-evaluation on display-only updates.
        model.previewPointSize = 36
        model.colourByFont = false
        _ = pane.body
        #expect(model.missingNote() == nil)
        #expect(model.missingNoteEvalCount == 4)
    }
    @Test func missingNoteCacheTellsCanonicallyEqualSamplesApart() throws {
        let rig = try ShellRig()
        let model = AppModel(services: rig.services)
        model.edit {
            $0.add(ShellFaces.make(text: "a\u{E9}"))
            $0.setSampleText("a\u{E9}")
        }
        #expect(model.missingNote() == nil)
        // Recipe.setSampleText ignores a canonically equal text, so pass through another one without asking for the
        // note. "e\u{301}" == "\u{E9}" as Strings, but the font lacks "e" and the combining accent.
        model.recipe.setSampleText("x")
        model.recipe.setSampleText("ae\u{301}")
        #expect(model.missingNote() != nil && model.missingNoteEvalCount == 2)
    }
    private final class ScanCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }
    @Test func sampleOnlyRefreshPublishesBuiltFileChangesToThePane() async throws {
        let f = try PreviewFixtureFonts()
        let m = f.model([f.a, f.b], text: "a漢")
        let url = f.root.appending(path: "Output.ttf")
        let a = try Data(contentsOf: URL(fileURLWithPath: f.a.path))
        let c = try Data(contentsOf: URL(fileURLWithPath: f.c.path))
        try a.write(to: url, options: .atomic)
        m.builtFont = .init(url: url, displayName: "Built", spec: m.recipe.forgeSpec())
        let editor = PreviewTextEditor.makeEditor(model: m)
        let pane = PreviewPane(model: m)
        let styler = try #require(editor.coordinator.styler)
        #expect(styler.configuration.isBuilt && m.missingNote() != nil)
        func observePane() -> ScanCounter {
            let invalidations = ScanCounter()
            withObservationTracking {
                _ = pane.body
            } onChange: {
                invalidations.increment()
            }
            return invalidations
        }

        let replaced = observePane()
        m.recipe.setSampleText("aΩ")
        #expect(replaced.count == 0)
        try c.write(to: url, options: .atomic)
        editor.coordinator.refreshFromViewUpdate()
        await shellEventually { replaced.count == 1 }
        #expect(styler.configuration.isBuilt && styler.configuration.source(of: "Ω") == 0)
        #expect(m.missingNote() == nil)

        let removed = observePane()
        try FileManager.default.removeItem(at: url)
        m.recipe.setSampleText("a漢")
        editor.coordinator.refreshFromViewUpdate()
        await shellEventually { removed.count == 1 }
        #expect(!styler.configuration.isBuilt && !m.previewConfiguration.isBuilt)
        #expect(m.missingNote() == nil)

        let restored = observePane()
        try a.write(to: url, options: .atomic)
        m.recipe.setSampleText("ab漢")
        editor.coordinator.refreshFromViewUpdate()
        await shellEventually { restored.count == 1 }
        #expect(styler.configuration.isBuilt && m.previewConfiguration.isBuilt)
        #expect(m.missingNote() != nil)
    }
    @Test func missingNoteReusesAnalysisInMixModeAndFallsBackInTrialAndBuiltModes() throws {
        let fixtures = try PreviewFixtureFonts()
        let model = fixtures.model([fixtures.a, fixtures.b], text: "a漢")
        let mixScans = ScanCounter()
        PreviewConfiguration.$missingScalarsObserver.withValue({ mixScans.increment() }) {
            #expect(model.missingNote() == nil)
            model.recipe.setSampleText("a漢한")
            #expect(model.missingNote()?.request == PickRequest(languageID: "korean"))
        }
        #expect(mixScans.count == 0)

        let trialScans = ScanCounter()
        model.trial = PreviewTrial(mix: Mix(fonts: [.init(face: fixtures.a)]), banner: "Trying")
        PreviewConfiguration.$missingScalarsObserver.withValue({ trialScans.increment() }) {
            #expect(model.missingNote() != nil)
        }
        #expect(trialScans.count == 1)
        model.trial = nil

        let builtScans = ScanCounter()
        model.builtFont = .init(
            url: URL(fileURLWithPath: fixtures.a.path), displayName: "Built", spec: model.forgeSpec)
        PreviewConfiguration.$missingScalarsObserver.withValue({ builtScans.increment() }) {
            #expect(model.missingNote() != nil)
        }
        #expect(builtScans.count == 1)
    }
    @Test func sampleSelectionLabelShortCircuitsLongCustomText() throws {
        let longCustom = String(repeating: "a漢한", count: 500)
        let longScans = ScanCounter()
        PreviewText.$samplePresetScanObserver.withValue({ longScans.increment() }) {
            #expect(PreviewText.sampleSelectionLabel(longCustom) == "Custom Text")
        }
        #expect(longScans.count == 0)

        let korean = try #require(Samples.presets.first { $0.id == "korean" })
        let presetScans = ScanCounter()
        PreviewText.$samplePresetScanObserver.withValue({ presetScans.increment() }) {
            #expect(PreviewText.sampleSelectionLabel(korean.text) == "Korean")
            #expect(
                PreviewText.sampleSelectionLabel(korean.text.decomposedStringWithCanonicalMapping) == "Custom Text")
        }
        #expect(presetScans.count == 2)
    }
    @Test func sizeSliderBindingSkipsUnchangedRoundedPointSize() throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            var count: Int { lock.withLock { value } }
            func increment() { lock.withLock { value += 1 } }
        }
        let rig = try ShellRig()
        let model = AppModel(services: rig.services)
        model.previewPointSize = 30
        let binding = PreviewPane.previewPointSizeBinding(for: model)
        let invalidations = Counter()
        withObservationTracking {
            _ = model.previewPointSize
        } onChange: {
            invalidations.increment()
        }
        binding.wrappedValue = 30.2
        binding.wrappedValue = 29.6
        #expect(model.previewPointSize == 30 && invalidations.count == 0)
        binding.wrappedValue = 31.4
        #expect(model.previewPointSize == 31 && invalidations.count == 1)
    }
}
