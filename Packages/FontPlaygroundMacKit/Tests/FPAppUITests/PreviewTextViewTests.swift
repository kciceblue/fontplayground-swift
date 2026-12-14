import AppKit
import CoreText
import FPCore
import FPMacServices
import Testing

@testable import FPAppUI

@MainActor struct PreviewTextViewTests {
    @Test func productionEditorDoesNotRetainEditingHistory() throws {
        let rig = try ShellRig(), model = AppModel(services: rig.services)
        model.recipe.setSampleText("")
        let editor = PreviewTextEditor.makeEditor(model: model)
        for _ in 0..<100 { editor.textView.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        #expect(model.recipe.sampleText.count == 100)
        #expect(editor.coordinator.recipeUpdates.isEmpty && editor.coordinator.styler.restyledRanges.isEmpty)
        #expect(editor.textView.textLayoutManager != nil)
    }
    @Test func editorIsTextKit2WithSubstitutionsOff() throws {
        let rig = try ShellRig(), m = AppModel(services: rig.services),
            e = PreviewTextEditor.makeEditor(model: m, recordHistory: true),
            v = e.textView
        #expect(v.textLayoutManager != nil && v.isRichText && v.allowsUndo)
        #expect(
            !v.usesFontPanel && !v.usesRuler && !v.usesInspectorBar && !v.importsGraphics && !v.allowsImageEditing
                && !v.allowsDocumentBackgroundColorChange)
        #expect(
            !v.isAutomaticQuoteSubstitutionEnabled && !v.isAutomaticDashSubstitutionEnabled
                && !v.isAutomaticTextReplacementEnabled && !v.isAutomaticSpellingCorrectionEnabled)
        #expect(
            !v.isContinuousSpellCheckingEnabled && !v.isGrammarCheckingEnabled && !v.isAutomaticLinkDetectionEnabled
                && !v.isAutomaticDataDetectionEnabled && !v.isAutomaticTextCompletionEnabled
                && !v.smartInsertDeleteEnabled)
        #expect(m.previewPointSize == 30 && !m.colourByFont && m.previewConfiguration.mode == .empty)
        #expect(PreviewText.placeholder == "Type something to see it in your font")
        #expect(v.textContainerInset == NSSize(width: 14, height: 14))
    }
    @Test func eachParagraphIsRestyledOnItsOwn() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a], text: "a\n漢\nb"),
            e = PreviewTextEditor.makeEditor(model: m, recordHistory: true), v = e.textView
        #expect(v.textStorage!.attribute(.backgroundColor, at: 2, effectiveRange: nil) != nil)
        #expect(
            [0, 1, 3, 4].allSatisfy { v.textStorage!.attribute(.backgroundColor, at: $0, effectiveRange: nil) == nil })
        e.coordinator.styler.resetRestyleLog(); v.insertText("c", replacementRange: NSRange(location: 4, length: 1))
        #expect(e.coordinator.styler.restyledRanges == [NSRange(location: 4, length: 1)])
        #expect(v.textLayoutManager != nil)
    }
    @Test func markedTextKeepsWorkingWhileRestyled() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "ab"),
            e = PreviewTextEditor.makeEditor(model: m, recordHistory: true), v = e.textView
        v.setSelectedRange(NSRange(location: 2, length: 0))
        v.setMarkedText(
            "h", selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        v.setMarkedText(
            "ha", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(v.markedRange() == NSRange(location: 2, length: 2) && m.recipe.sampleText == "ab")
        #expect(v.textStorage!.attribute(.font, at: 2, effectiveRange: nil) != nil)
        v.insertText("漢", replacementRange: v.markedRange())
        #expect(!v.hasMarkedText() && m.recipe.sampleText == "ab漢")
        #expect(previewURL(previewFont(v, at: 2))?.path == f.b.path)
        #expect(e.coordinator.recipeUpdates == ["ab漢"] && v.textLayoutManager != nil)
    }
    @Test func pasteIsPlainText() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a], text: ""),
            e = PreviewTextEditor.makeEditor(model: m, recordHistory: true),
            v = e.textView
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("fp-preview-" + UUID().uuidString));
        defer { pasteboard.releaseGlobally() }
        let rich = NSAttributedString(
            string: "bold big", attributes: [.font: NSFont.boldSystemFont(ofSize: 40), .foregroundColor: NSColor.red])
        let rtf = try rich.data(
            from: NSRange(location: 0, length: rich.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        pasteboard.declareTypes([.rtf, .string], owner: nil); pasteboard.setData(rtf, forType: .rtf);
        pasteboard.setString("bold big", forType: .string)
        #expect(v.readSelection(from: pasteboard)); #expect(v.string == "bold big")
        #expect(v.readablePasteboardTypes == [.string] && v.acceptableDragTypes == [.string])
        #expect(CTFontGetSize(previewFont(v, at: 0)) == 30 && previewURL(previewFont(v, at: 0))?.path == f.a.path)
        #expect(!CTFontGetSymbolicTraits(previewFont(v, at: 0)).contains(.boldTrait))
        #expect(v.textStorage!.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .textColor)
        #expect(v.textLayoutManager != nil)
    }
    @Test func editsSamplesAndUndo() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "original"),
            e = PreviewTextEditor.makeEditor(model: m, recordHistory: true), v = e.textView
        m.recipe.setSampleText("ab"); e.coordinator.refresh(); e.coordinator.refresh()
        #expect(e.coordinator.recipeUpdates.isEmpty && !v.undoManager!.canUndo)
        v.setSelectedRange(NSRange(location: 2, length: 0));
        v.insertText("c", replacementRange: NSRange(location: NSNotFound, length: 0));
        v.insertText("1", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(e.coordinator.recipeUpdates == ["abc", "abc1"])
        #expect([2, 3].allSatisfy { v.textStorage!.attribute(.font, at: $0, effectiveRange: nil) != nil })
        let canUndo = v.undoManager!.canUndo; m.colourByFont = true; m.previewPointSize = 20; e.coordinator.refresh()
        #expect(e.coordinator.recipeUpdates == ["abc", "abc1"] && v.undoManager!.canUndo == canUndo)
        // A menu action arrives in its own AppKit event, after the typing event closes.
        while v.undoManager!.groupingLevel > 0 { v.undoManager!.endUndoGrouping() }
        v.undoManager!.beginUndoGrouping()
        m.applySample(id: "korean"); #expect(m.recipe.sampleText == Samples.presets.first { $0.id == "korean" }!.text)
        #expect(PreviewText.sampleSelectionLabel(m.recipe.sampleText) == "Korean")
        v.undoManager!.undo(); #expect(v.string == "abc1"); #expect(m.recipe.sampleText == "abc1")
        #expect(PreviewText.sampleSelectionLabel(m.recipe.sampleText) == "Custom Text")
        v.undoManager!.redo();
        #expect(v.string == Samples.presets.first { $0.id == "korean" }!.text && m.recipe.sampleText == v.string)
        #expect(PreviewText.sampleSelectionLabel(m.recipe.sampleText) == "Korean")
        #expect(v.textLayoutManager != nil)
    }
    @Test("UI-M6: pinch, command-scroll and keys zoom") func uiM6PinchScrollAndKeysZoom() throws {
        #expect(
            PreviewZoom.size(from: 30, magnification: 0.5) == 45
                && PreviewZoom.size(from: 30, magnification: -0.9) == 10
                && PreviewZoom.size(from: 90, magnification: 0.5) == 96)
        var carry = 0.0; #expect(PreviewZoom.scrollSteps(delta: 7, precise: true, carry: &carry) == 0);
        #expect(PreviewZoom.scrollSteps(delta: 10, precise: true, carry: &carry) == 2 && carry == 1)
        let rig = try ShellRig(), m = AppModel(services: rig.services),
            e = PreviewTextEditor.makeEditor(model: m, recordHistory: true),
            origin = e.scrollView.contentView.bounds.origin
        let cg = try #require(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 16, wheel2: 0, wheel3: 0));
        cg.flags = .maskCommand
        e.textView.scrollWheel(with: try #require(NSEvent(cgEvent: cg)))
        #expect(m.previewPointSize == 32 && e.scrollView.contentView.bounds.origin == origin)
        cg.flags = []; e.textView.scrollWheel(with: try #require(NSEvent(cgEvent: cg)));
        #expect(m.previewPointSize == 32)
        m.previewPointSize = 30; m.zoomPreviewIn(); #expect(m.previewPointSize == 36)
        m.previewPointSize = 30; m.zoomPreviewOut(); #expect(m.previewPointSize == 24)
        m.resetPreviewZoom(); #expect(m.previewPointSize == 30); m.previewPointSize = 96; m.zoomPreviewIn();
        #expect(m.previewPointSize == 96); m.previewPointSize = 10; m.zoomPreviewOut();
        #expect(m.previewPointSize == 10)
        #expect(e.textView.textLayoutManager != nil)
    }
    @Test func combinedTextAndModeRefreshRestylesOnce() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "ab"),
            e = PreviewTextEditor.makeEditor(model: m, recordHistory: true), v = e.textView
        let styler = try #require(e.coordinator.styler)
        styler.resetRestyleLog()
        let runsBefore = styler.runComputeCount
        let updatedText = "ac漢\nb"
        m.recipe.setSampleText(updatedText)
        m.trial = PreviewTrial(mix: Mix(fonts: [.init(face: f.b), .init(face: f.a)]), banner: "Trying")
        e.coordinator.refresh()

        #expect(v.string == updatedText)
        #expect(styler.restyledRanges == [NSRange(location: 0, length: (updatedText as NSString).length)])
        #expect(styler.runComputeCount == runsBefore + 2)
        #expect(previewURL(previewFont(v, at: 0))?.path == f.b.path)
        #expect(previewURL(previewFont(v, at: 1))?.path == f.a.path)
        #expect(previewURL(previewFont(v, at: 2))?.path == f.b.path)
    }
    @Test func presetSelectionSupersedesAnUnrenderedSampleOutsideComposition() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "ab")
        let editor = PreviewTextEditor.makeEditor(model: m)
        m.recipe.setSampleText("external")
        m.applySample(id: "korean")
        let preset = try #require(Samples.presets.first { $0.id == "korean" })
        #expect(m.recipe.sampleText == preset.text && editor.textView.string == preset.text)
        #expect(editor.coordinator.syncedSampleTextRevision == m.sampleTextRevision)
    }
    @Test(arguments: [false, true])
    func presetChosenImmediatelyAfterUnmarkSupersedesTheDeferredSample(newerRevision: Bool) async throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "ab")
        let e = PreviewTextEditor.makeEditor(model: m, recordHistory: true)
        let v = e.textView
        v.setSelectedRange(NSRange(location: 2, length: 0))
        v.setMarkedText(
            "ha", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        m.recipe.setSampleText("external")
        e.coordinator.refresh()
        v.unmarkText()
        if newerRevision { m.recipe.setSampleText("newer") }
        m.applySample(id: "korean")
        let preset = try #require(Samples.presets.first { $0.id == "korean" })
        #expect(m.recipe.sampleText == preset.text && v.string == preset.text)
        await Task.yield()
        #expect(m.recipe.sampleText == preset.text && v.string == preset.text)
        #expect(e.coordinator.syncedSampleTextRevision == m.sampleTextRevision)
        #expect(e.coordinator.recipeUpdates == [preset.text])
    }
    @Test(arguments: [false, true])
    func presetDuringCompositionIsOneUndoableEdit(reselect: Bool) async throws {
        let preset = try #require(Samples.presets.first { $0.id == "korean" })
        let initial = reselect ? preset.text : "ab"
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: initial)
        let e = PreviewTextEditor.makeEditor(model: m)
        let v = e.textView, undo = try #require(v.undoManager)
        v.setSelectedRange(NSRange(location: (initial as NSString).length, length: 0))
        v.setMarkedText(
            "ha", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        m.applySample(id: "korean")
        e.coordinator.refresh()
        #expect(v.hasMarkedText() && v.string == initial + "ha" && m.recipe.sampleText == preset.text)
        v.insertText("漢", replacementRange: v.markedRange())
        await shellEventually { v.string == preset.text }
        #expect(v.string == preset.text && m.recipe.sampleText == preset.text && undo.canUndo)
        undo.undo()
        #expect(v.string == initial + "漢" && m.recipe.sampleText == v.string)
        undo.redo()
        #expect(v.string == preset.text && m.recipe.sampleText == v.string)
    }
    @Test(arguments: [false, true])
    func deferredPresetsUndoToTheNewDocument(chooseBothWhileMarked: Bool) async throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "old")
        let e = PreviewTextEditor.makeEditor(model: m), v = e.textView
        let undo = try #require(v.undoManager)
        let korean = try #require(Samples.presets.first { $0.id == "korean" })
        let english = try #require(Samples.presets.first { $0.id == "english" })
        v.setSelectedRange(NSRange(location: 3, length: 0))
        v.setMarkedText(
            "ha", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        m.recipe.setSampleText("new document")
        if chooseBothWhileMarked { e.coordinator.refresh() }
        m.applySample(id: korean.id)
        if !chooseBothWhileMarked { v.unmarkText() }
        m.applySample(id: english.id)
        if chooseBothWhileMarked { v.unmarkText() }
        await shellEventually { v.string == english.text }
        #expect(v.string == english.text && m.recipe.sampleText == v.string)
        undo.undo()
        #expect(v.string == korean.text && m.recipe.sampleText == v.string)
        undo.undo()
        #expect(v.string == "new document" && m.recipe.sampleText == v.string && !undo.canUndo)
    }
    @Test func documentReplacementSupersedesAPresetDuringComposition() async throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "ab")
        let e = PreviewTextEditor.makeEditor(model: m), v = e.textView
        v.setMarkedText(
            "ha", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        m.applySample(id: "korean")
        m.recipe.setSampleText("external")
        v.unmarkText()
        await shellEventually { v.string == "external" }
        #expect(m.recipe.sampleText == v.string && v.string == "external")
        #expect(v.undoManager?.canUndo == false)
    }
    @Test(arguments: [false, true])
    func documentBeforeFirstCommitDoesNotRequireAViewRefresh(matchesCommit: Bool) async throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "a")
        let e = PreviewTextEditor.makeEditor(model: m), v = e.textView
        let undo = try #require(v.undoManager)
        v.insertText("b", replacementRange: NSRange(location: 1, length: 0))
        #expect(undo.canUndo)
        v.setMarkedText(
            "ha", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: 2, length: 0))
        let expected = matchesCommit ? "ab漢" : "external"
        m.recipe.setSampleText(expected)
        let revision = m.sampleTextRevision
        v.insertText("漢", replacementRange: v.markedRange())
        await shellEventually { e.coordinator.syncedSampleTextRevision == revision }
        #expect(v.string == expected && m.recipe.sampleText == expected && !undo.canUndo)
    }
    @Test func matchingCommittedTextStillStartsANewDocumentHistory() async throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "a")
        let e = PreviewTextEditor.makeEditor(model: m), v = e.textView
        let undo = try #require(v.undoManager)
        let preset = try #require(Samples.presets.first { $0.id == "korean" })
        v.insertText("b", replacementRange: NSRange(location: 1, length: 0))
        #expect(undo.canUndo)
        v.setMarkedText(
            "ha", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: 2, length: 0))
        m.recipe.setSampleText("ab漢")
        m.applySample(id: preset.id)
        v.insertText("漢", replacementRange: v.markedRange())
        await shellEventually { v.string == preset.text }
        undo.undo()
        #expect(v.string == "ab漢" && m.recipe.sampleText == v.string && !undo.canUndo)
    }
    @Test func ordinaryEditAfterUnmarkWinsOverAnUnrenderedRevision() async throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "ab")
        let e = PreviewTextEditor.makeEditor(model: m), v = e.textView
        v.setMarkedText(
            "h", selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: 2, length: 0))
        m.recipe.setSampleText("external")
        e.coordinator.refresh()
        v.unmarkText()
        m.recipe.setSampleText("newer")
        let committed = v.string
        v.insertText("c", replacementRange: NSRange(location: (committed as NSString).length, length: 0))
        await Task.yield()
        e.coordinator.refresh()
        #expect(v.string == committed + "c" && m.recipe.sampleText == v.string)
    }
    enum SampleArrival: CaseIterable, Sendable { case none, beforeRefresh, afterRefresh }
    @Test(arguments: SampleArrival.allCases)
    func consecutiveCompositionsRespectTheLatestSample(arrival: SampleArrival) async throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "ab")
        let e = PreviewTextEditor.makeEditor(model: m, recordHistory: true)
        let v = e.textView
        let insertion = NSRange(location: NSNotFound, length: 0)
        let caret = NSRange(location: 1, length: 0)
        v.setSelectedRange(NSRange(location: 2, length: 0))
        v.setMarkedText("h", selectedRange: caret, replacementRange: insertion)
        m.recipe.setSampleText("external")
        e.coordinator.refresh()
        v.unmarkText()

        let first = v.string
        v.setSelectedRange(NSRange(location: (first as NSString).length, length: 0))
        v.setMarkedText("k", selectedRange: caret, replacementRange: insertion)
        if arrival == .beforeRefresh { m.recipe.setSampleText("newer") }
        e.coordinator.refresh()
        #expect(v.hasMarkedText())
        await Task.yield()
        if arrival == .afterRefresh { m.recipe.setSampleText("newer") }
        v.insertText("漢", replacementRange: v.markedRange())
        let expected = arrival == .none ? first + "漢" : "newer"
        await shellEventually { v.string == expected && m.recipe.sampleText == expected }
        #expect(m.recipe.sampleText == expected && v.string == expected)
        #expect(e.coordinator.syncedSampleTextRevision == m.sampleTextRevision)
    }
    @Test(arguments: [false, true])
    func externalSampleTextUpdateDefersUntilMarkedTextEnds(repeatedCallback: Bool) async throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "ab"),
            e = PreviewTextEditor.makeEditor(model: m, recordHistory: true), v = e.textView
        v.setSelectedRange(NSRange(location: 2, length: 0))
        v.setMarkedText(
            "ha", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(v.hasMarkedText())

        let revisionBefore = e.coordinator.syncedSampleTextRevision
        m.recipe.setSampleText("external")
        e.coordinator.refreshFromViewUpdate()

        #expect(v.hasMarkedText())
        #expect(v.string == "abha")
        #expect(e.coordinator.syncedSampleTextRevision == revisionBefore)

        v.unmarkText()
        // A second synchronous IME callback must not publish the old editor before the queued refresh.
        if repeatedCallback {
            e.coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: v))
        }
        #expect(m.recipe.sampleText == "external")
        #expect(!v.hasMarkedText())
        await shellEventually { v.string == "external" }

        #expect(v.string == "external" && m.recipe.sampleText == "external")
        #expect(e.coordinator.recipeUpdates.isEmpty)
        #expect(e.coordinator.syncedSampleTextRevision == m.sampleTextRevision)
    }
    @Test func interactiveZoomBurstCoalescesToOneStylerPass() async throws {
        let f = try PreviewFixtureFonts()
        let m = f.model([f.a, f.b], text: "a漢")
        let e = PreviewTextEditor.makeEditor(model: m)
        let styler = try #require(e.coordinator.styler)
        let beforeRebuild = styler.fontRebuildCount

        for size in [31, 32, 33, 34, 35] {
            e.textView.onZoom(size)
        }
        #expect(m.previewPointSize == 35 && e.textView.pointSize == 35)
        #expect(styler.fontRebuildCount == beforeRebuild)

        await e.coordinator.pointSizeRefreshTask?.value
        #expect(styler.fontRebuildCount == beforeRebuild + 1)
        #expect(styler.configuration.pointSize == 35)
        #expect(CTFontGetSize(previewFont(e.textView, at: 0)) == 35)

        let afterPinchRebuild = styler.fontRebuildCount
        for size in [40, 41, 42] {
            m.previewPointSize = size
            e.coordinator.refreshFromViewUpdate()
        }
        #expect(styler.fontRebuildCount == afterPinchRebuild)
        await e.coordinator.pointSizeRefreshTask?.value
        #expect(styler.fontRebuildCount == afterPinchRebuild + 1)
        #expect(styler.configuration.pointSize == 42)
        #expect(CTFontGetSize(previewFont(e.textView, at: 0)) == 42)
    }
}
