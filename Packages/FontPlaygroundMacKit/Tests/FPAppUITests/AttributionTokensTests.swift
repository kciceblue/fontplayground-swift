import AppKit
import CoreText
import FPCore
import FPMacServices
import Testing

@testable import FPAppUI

@MainActor @Suite struct AttributionTokensTests {
    @Test func tokensProvideUniqueOneBasedNumbersAndFiveDistinctPatterns() {
        let tokens = (0..<6).map { MixPalette.attributionToken(forMaterialAt: $0) }
        #expect(tokens.map(\.badgeNumber) == [1, 2, 3, 4, 5, 6])
        let firstFiveStyles = Set(tokens.prefix(5).map(\.underlineStyle.rawValue))
        #expect(firstFiveStyles.count == 5)
        #expect(tokens[0].underlineStyle == .single)
        #expect(tokens[1].underlineStyle == .double)
        #expect(tokens[2].underlineStyle == [.single, .patternDot])
        #expect(tokens[3].underlineStyle == [.single, .patternDash])
        #expect(tokens[4].underlineStyle == [.single, .patternDashDot])
        #expect(tokens[5].pattern == tokens[0].pattern)
        #expect(tokens[5].badgeNumber == 6 && tokens[5].badgeNumber != tokens[0].badgeNumber)
    }

    @Test func stylerSetsAndClearsUnderlineAndToolTipAttributes() throws {
        let f = try PreviewFixtureFonts()
        let m = f.model([f.a, f.b, f.c], text: "a漢→한")
        m.colourByFont = true
        let e = PreviewTextEditor.makeEditor(model: m)
        let storage = try #require(e.textView.textStorage)
        let baseLineHeight = try #require(
            storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        ).minimumLineHeight

        for (offset, expectedIndex, expectedToolTip) in [
            (0, 0, "#1 Fixture A Regular"),
            (1, 1, "#2 Fixture B Bold"),
            (2, 2, "#3 Fixture C Regular"),
        ] {
            let token = MixPalette.attributionToken(forMaterialAt: expectedIndex)
            let style = storage.attribute(.underlineStyle, at: offset, effectiveRange: nil) as? Int
            #expect(style == token.underlineStyle.rawValue)
            #expect(storage.attribute(.underlineColor, at: offset, effectiveRange: nil) as? NSColor == token.colour)
            #expect(storage.attribute(.toolTip, at: offset, effectiveRange: nil) as? String == expectedToolTip)
        }
        // Missing character has no underline, keeps missing background and tooltip.
        #expect(storage.attribute(.underlineStyle, at: 3, effectiveRange: nil) == nil)
        #expect(storage.attribute(.toolTip, at: 3, effectiveRange: nil) as? String == PreviewText.missingRunToolTip)
        #expect(e.textView.textLayoutManager != nil)

        // Turning Colour by Font off clears underlines and tooltips while preserving line height.
        m.colourByFont = false
        e.coordinator.refresh()
        for offset in 0..<4 {
            #expect(storage.attribute(.underlineStyle, at: offset, effectiveRange: nil) == nil)
            #expect(storage.attribute(.underlineColor, at: offset, effectiveRange: nil) == nil)
            #expect(storage.attribute(.toolTip, at: offset, effectiveRange: nil) == nil)
        }
        let offLineHeight = try #require(
            storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        ).minimumLineHeight
        #expect(abs(offLineHeight - baseLineHeight) < 0.001)

        // Built-font mode never draws mix underlines or tooltips even if Colour by Font is on.
        m.colourByFont = true
        m.builtFont = .init(url: URL(fileURLWithPath: f.a.path), displayName: "Built", spec: m.recipe.forgeSpec())
        e.coordinator.refresh()
        for offset in 0..<4 {
            #expect(storage.attribute(.underlineStyle, at: offset, effectiveRange: nil) == nil)
            #expect(storage.attribute(.underlineColor, at: offset, effectiveRange: nil) == nil)
            #expect(storage.attribute(.toolTip, at: offset, effectiveRange: nil) == nil)
        }
        #expect(m.previewCaretAttribution == nil)
    }

    @Test func caretAttributionTracksFiveFontsMissingAndAstralWithoutUndo() throws {
        let faces = [
            ShellFaces.make("Font One", style: "Regular", path: "/1.ttf", text: "a "),
            ShellFaces.make("Font Two", style: "Medium", path: "/2.ttf", text: "漢 "),
            ShellFaces.make("Font Three", style: "W3", path: "/3.ttf", text: "あ "),
            ShellFaces.make("Font Four", style: "Regular", path: "/4.ttf", text: "한 "),
            ShellFaces.make("Font Five", style: "Bold", path: "/5.ttf", text: "ب "),
        ]
        let mix = Mix(fonts: faces.map { .init(face: $0) })
        let config = PreviewConfiguration(mode: .mix(mix), pointSize: 30, colourByFont: true)
        let text = "a漢あ한ب𠀀"

        let expected: [(Int, PreviewCaretAttribution)] = [
            (0, .attributed(token: MixAttributionToken(materialIndex: 0), family: "Font One", style: "Regular")),
            (1, .attributed(token: MixAttributionToken(materialIndex: 1), family: "Font Two", style: "Medium")),
            (2, .attributed(token: MixAttributionToken(materialIndex: 2), family: "Font Three", style: "W3")),
            (3, .attributed(token: MixAttributionToken(materialIndex: 3), family: "Font Four", style: "Regular")),
            (4, .attributed(token: MixAttributionToken(materialIndex: 4), family: "Font Five", style: "Bold")),
            (5, .missing(character: "𠀀")),
            (7, .missing(character: "𠀀")),
        ]
        for (offset, want) in expected {
            let got = PreviewAttribution.caretAttribution(
                in: text, selectedRange: NSRange(location: offset, length: 0), configuration: config)
            #expect(got == want)
        }
        #expect(
            PreviewText.caretAttributionText(expected[4].1, locale: Locale(identifier: "en_US"))
                == "Cursor at #5 Font Five Bold")
        #expect(
            PreviewText.caretAttributionText(expected[5].1, locale: Locale(identifier: "en_US"))
                == "Missing character “𠀀” — no font in your recipe covers it")

        // Selection movement in the editor updates previewCaretAttribution without registering undo or mutating text.
        let f = try PreviewFixtureFonts()
        let m = f.model([f.a, f.b], text: "a漢한")
        let e = PreviewTextEditor.makeEditor(model: m, recordHistory: true)
        let initialText = m.recipe.sampleText
        e.textView.setSelectedRange(NSRange(location: 1, length: 0))
        e.coordinator.textViewDidChangeSelection(Notification(name: NSTextView.didChangeSelectionNotification))
        #expect(
            m.previewCaretAttribution
                == .attributed(token: MixAttributionToken(materialIndex: 1), family: "Fixture B", style: "Bold"))
        e.textView.setSelectedRange(NSRange(location: 2, length: 0))
        e.coordinator.textViewDidChangeSelection(Notification(name: NSTextView.didChangeSelectionNotification))
        #expect(m.previewCaretAttribution == .missing(character: "한"))
        #expect(m.recipe.sampleText == initialText)
        #expect(e.coordinator.recipeUpdates.isEmpty)
        #expect(e.textView.undoManager?.canUndo == false)
        #expect(e.textView.textLayoutManager != nil)
    }

    @Test func accessibilityAttributedStringExposesPerRunAttributionAndCoalescesAnnouncements() async throws {
        let f = try PreviewFixtureFonts()
        let m = f.model([f.a, f.b], text: "a漢한")
        m.colourByFont = true
        let e = PreviewTextEditor.makeEditor(model: m)
        let v = e.textView

        let axString = try #require(v.accessibilityAttributedString(for: NSRange(location: 0, length: 3)))
        let axFontKey = NSAttributedString.Key(rawValue: "AXFont")
        let firstFont = try #require(axString.attribute(axFontKey, at: 0, effectiveRange: nil) as? [String: Any])
        let secondFont = try #require(axString.attribute(axFontKey, at: 1, effectiveRange: nil) as? [String: Any])
        #expect(firstFont["AXVisibleName"] as? String == "#1 Fixture A Regular")
        #expect(secondFont["AXVisibleName"] as? String == "#2 Fixture B Bold")
        // The standard AX custom-text attribute carries each run's label, missing runs included.
        #expect(
            axString.attribute(.accessibilityCustomText, at: 0, effectiveRange: nil) as? [String]
                == ["Font #1, Fixture A Regular, solid underline"])
        #expect(
            axString.attribute(.accessibilityCustomText, at: 1, effectiveRange: nil) as? [String]
                == ["Font #2, Fixture B Bold, double underline"])
        #expect(
            axString.attribute(.accessibilityCustomText, at: 2, effectiveRange: nil) as? [String]
                == ["Missing character “한”, not covered by any font"])
        #expect(v.textLayoutManager != nil)

        // Rapid caret changes coalesce so only the final attribution is announced.
        let a = PreviewCaretAttribution.attributed(
            token: MixAttributionToken(materialIndex: 0), family: "Fixture A", style: "Regular")
        let b = PreviewCaretAttribution.attributed(
            token: MixAttributionToken(materialIndex: 1), family: "Fixture B", style: "Bold")
        var announced: [String] = []
        v.announcementDelay = .milliseconds(20)
        v.announcementHandler = { announced.append($0) }
        v.scheduleAttributionAnnouncement(for: a)
        v.scheduleAttributionAnnouncement(for: b)
        try await Self.waitUntil { announced.count == 1 }
        #expect(announced == ["Font #2, Fixture B Bold, double underline"])

        // B announced; C pending; back to B before the delay: C is cancelled, B is not repeated.
        let c = PreviewCaretAttribution.missing(character: "한")
        v.scheduleAttributionAnnouncement(for: c)
        v.scheduleAttributionAnnouncement(for: b)
        try await Task.sleep(for: .milliseconds(80))
        #expect(announced == ["Font #2, Fixture B Bold, double underline"])

        // With Colour by Font off no underline is drawn, so neither VoiceOver path describes one.
        m.colourByFont = false
        e.coordinator.refresh()
        let plain = try #require(v.accessibilityAttributedString(for: NSRange(location: 0, length: 3)))
        #expect(
            plain.attribute(.accessibilityCustomText, at: 1, effectiveRange: nil) as? [String]
                == ["Font #2, Fixture B Bold"])
        v.scheduleAttributionAnnouncement(for: a)
        try await Self.waitUntil { announced.count == 2 }
        #expect(announced.last == "Font #1, Fixture A Regular")
        #expect(
            PreviewText.runAccessibilityLabel(b, showsPattern: false, locale: Locale(identifier: "en"))
                == "Font #2, Fixture B Bold")
    }

    @Test func voiceOverSpeaksOnNavigationButNotWhileTypingComposingOrUndoing() async throws {
        let f = try PreviewFixtureFonts()
        let m = f.model([f.a, f.b], text: "漢a")
        m.colourByFont = true
        let e = PreviewTextEditor.makeEditor(model: m)
        let v = e.textView
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = e.scrollView
        #expect(window.makeFirstResponder(v))
        var announced: [String] = []
        v.announcementDelay = .milliseconds(5)
        v.announcementHandler = { announced.append($0) }
        let fontA = "Font #1, Fixture A Regular, solid underline"
        let fontB = "Font #2, Fixture B Bold, double underline"
        let end = NSRange(location: NSNotFound, length: 0)
        // Each step is its own event, as at the keyboard: an edit only silences the turn it happens in.
        func expectSilent(_ comment: Comment, after step: () -> Void) async throws {
            let before = announced
            step()
            try await Task.sleep(for: .milliseconds(40))
            #expect(announced == before, comment)
        }
        func expectSpoken(_ message: String, after step: () -> Void) async throws {
            let count = announced.count
            step()
            try await Self.waitUntil { announced.count > count }
            #expect(Array(announced.dropFirst(count)) == [message])
        }

        // Caret at the end, after Latin text: font #1 is the last font announced.
        try await expectSpoken(fontA) { v.setSelectedRange(NSRange(location: 2, length: 0)) }
        // Pinyin-style composition: neither the marked text nor the committed character (font #2) speaks.
        for pinyin in ["n", "ni"] {
            try await expectSilent("marked \(pinyin)") {
                v.setMarkedText(
                    pinyin, selectedRange: NSRange(location: pinyin.count, length: 0), replacementRange: end)
            }
            #expect(v.hasMarkedText())
        }
        try await expectSilent("commit") { v.insertText("漢", replacementRange: end) }
        #expect(!v.hasMarkedText())
        // Typing, deleting, undoing and redoing characters no font covers stays silent too.
        for character in ["x", "y"] {
            try await expectSilent("type \(character)") { v.insertText(character, replacementRange: end) }
        }
        try await expectSilent("delete") { v.deleteBackward(nil) }
        try await expectSilent("retype") { v.insertText("y", replacementRange: end) }
        try await expectSilent("undo") { v.undoManager?.undo() }
        try await expectSilent("redo") { v.undoManager?.redo() }
        #expect(v.string == "漢a漢xy")
        #expect(announced == [fontA])

        // Navigation speaks again. Neighbouring uncovered characters are one missing run, announced once.
        try await expectSpoken("Missing character “y”, not covered by any font") { v.moveLeft(nil) }
        try await expectSilent("x is in the same missing run") { v.moveLeft(nil) }
        try await expectSpoken(fontB) { v.moveLeft(nil) }
        try await expectSpoken(fontA) { v.moveLeft(nil) }
        // A whole-text replacement (a sample preset) and a model update are edits, not navigation.
        try await expectSilent("replace all") { _ = m.previewController.replaceAllUndoably(with: "a漢") }
        m.edit { $0.setSampleText("ax") }
        try await expectSilent("model text") { e.coordinator.refresh() }
        #expect(v.string == "ax")
    }

    @Test func caretAttributionMatchesTheStyledRunAtEveryOffset() throws {
        let faces = [
            ShellFaces.make("Font One", style: "Regular", path: "/1.ttf", text: "ax "),
            ShellFaces.make("Font Two", style: "Medium", path: "/2.ttf", text: "漢 "),
        ]
        let config = PreviewConfiguration(
            mode: .mix(Mix(fonts: faces.map { .init(face: $0) })), pointSize: 30, colourByFont: true)
        // "\n漢": the first paragraph has no visible scalar, so the styler gives its newline font #1, not #2.
        for text in ["\n漢", "漢\r\n a", "a  漢\n\n한 x", " 𠀀x\u{2028}漢", "漢 \u{200B}"] {
            let ns = text as NSString
            var styled: [Int?] = []
            var start = 0
            while start < ns.length {
                let paragraph = ns.paragraphRange(for: NSRange(location: start, length: 0))
                for run in PreviewRuns.runs(ns.substring(with: paragraph)[...], source: config.source) {
                    styled += Array(repeating: run.source, count: run.range.length)
                }
                start = NSMaxRange(paragraph)
            }
            for offset in 0..<ns.length {
                let got = PreviewAttribution.caretAttribution(
                    in: text, selectedRange: NSRange(location: offset, length: 0), configuration: config)
                let index: Int? =
                    switch got {
                    case .attributed(let token, _, _): token.materialIndex
                    case .missing, nil: nil
                    }
                #expect(index == styled[offset], "\(text.debugDescription) at \(offset)")
            }
        }
    }

    private static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    }
}
