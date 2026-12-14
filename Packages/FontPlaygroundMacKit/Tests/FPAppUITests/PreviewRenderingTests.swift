import AppKit
import CoreText
import FPCore
import FPMacServices
import Testing

@testable import FPAppUI

@MainActor @Suite struct PreviewRenderingTests {
    @Test func eachCharacterIsDrawnInTheFontThatDrawsIt() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b]), e = PreviewTextEditor.makeEditor(model: m),
            v = e.textView
        #expect((0..<4).map { previewURL(previewFont(v, at: $0))?.path } == [f.a.path, f.a.path, f.b.path, f.a.path])
        #expect(PreviewRuns.sources("ab漢c"[...].unicodeScalars, source: m.previewConfiguration.source) == [0, 0, 1, 0])
        let runs = RunInspector.runs(of: v.textStorage!)
        #expect(
            runs.map(\.range) == [
                NSRange(location: 0, length: 2), NSRange(location: 2, length: 1), NSRange(location: 3, length: 1),
            ])
        #expect(previewURL(v.typingAttributes[.font] as! CTFont)?.path == f.a.path)
        #expect(m.previewConfiguration.missingScalars(in: v.string).isEmpty && v.textLayoutManager != nil)
    }
    @Test func sizeAndScaleReachTheRuns() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b]);
        m.edit { $0.setAdjustments(for: f.b.key, weight: nil, scale: 0.8) }
        let e = PreviewTextEditor.makeEditor(model: m), v = e.textView
        #expect(CTFontGetSize(previewFont(v, at: 0)) == 30 && CTFontGetSize(previewFont(v, at: 2)) == 24)
        m.previewPointSize = 20; e.coordinator.refresh()
        #expect(CTFontGetSize(previewFont(v, at: 0)) == 20 && CTFontGetSize(previewFont(v, at: 2)) == 16)
        #expect(CTFontGetSize(v.typingAttributes[.font] as! CTFont) == 20)
        m.trial = PreviewTrial(mix: Mix(fonts: [.init(face: f.a), .init(face: f.b, scale: 0.5)]), banner: "test")
        m.previewPointSize = 30; m.recipe.setSampleText(" 漢 a"); e.coordinator.refresh()
        #expect(CTFontGetSize(previewFont(v, at: 0)) == 15 && CTFontGetSize(previewFont(v, at: 2)) == 15)
    }
    @Test func variableWeightAndSyntheticBoldApproximation() throws {
        let f = try PreviewFixtureFonts()
        let (m, v, c) = f.styled(Mix(fonts: [.init(face: f.v, weight: 700)]), text: "ab")
        let variations = CTFontCopyVariation(previewFont(v, at: 0)) as? [NSNumber: NSNumber]
        #expect(variations?[NSNumber(value: 0x77676874)]?.doubleValue == 700)
        for (weight, stroke, kern) in [(700, -6.0, 1.8), (430, 0.0, 0.0), (1000, -10.0, 3.0), (300, 0.0, 0.0)] {
            m.trial = PreviewTrial(mix: Mix(fonts: [.init(face: f.a, weight: weight)]), banner: ""); c.refresh()
            let attrs = v.textStorage!.attributes(at: 0, effectiveRange: nil)
            #expect((attrs[.strokeWidth] as? Double ?? 0) == stroke)
            #expect(abs((attrs[.kern] as? Double ?? 0) - kern) < 0.0001)
            if stroke == 0 { #expect(attrs[.strokeWidth] == nil && attrs[.kern] == nil) }
        }
    }
    @Test func missingIsMarkedButSpacesAndJoinersNeverAre() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a], text: "a 漢‍b"), e = PreviewTextEditor.makeEditor(model: m),
            v = e.textView, thickDashed = NSUnderlineStyle([.thick, .patternDash]).rawValue
        #expect(
            v.textStorage!.attribute(.backgroundColor, at: 2, effectiveRange: nil) as? NSColor
                == MixPalette.missingBackground)
        #expect(v.textStorage!.attribute(.underlineStyle, at: 2, effectiveRange: nil) as? Int == thickDashed)
        #expect(
            v.textStorage!.attribute(.underlineColor, at: 2, effectiveRange: nil) as? NSColor
                == MixPalette.missingUnderline)
        #expect(previewURL(previewFont(v, at: 2))?.path == f.a.path)
        #expect(
            [0, 1, 3, 4].allSatisfy {
                v.textStorage!.attribute(.backgroundColor, at: $0, effectiveRange: nil) == nil
                    && v.textStorage!.attribute(.underlineStyle, at: $0, effectiveRange: nil) == nil
                    && v.textStorage!.attribute(.underlineColor, at: $0, effectiveRange: nil) == nil
            })
        #expect(v.typingAttributes[.underlineStyle] == nil && v.typingAttributes[.underlineColor] == nil)
        #expect(m.previewConfiguration.missingScalars(in: v.string).map(String.init) == ["漢"])
        m.recipe.setSampleText(" 漢 "); e.coordinator.refresh()
        #expect(
            [0, 2].allSatisfy {
                v.textStorage!.attribute(.backgroundColor, at: $0, effectiveRange: nil) == nil
                    && v.textStorage!.attribute(.underlineStyle, at: $0, effectiveRange: nil) == nil
                    && v.textStorage!.attribute(.underlineColor, at: $0, effectiveRange: nil) == nil
            })
        #expect(v.textStorage!.attribute(.underlineStyle, at: 1, effectiveRange: nil) as? Int == thickDashed)
        #expect(
            v.textStorage!.attribute(.underlineColor, at: 1, effectiveRange: nil) as? NSColor
                == MixPalette.missingUnderline)
    }
    @Test func colourByFont() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "a漢한"); m.colourByFont = true
        let e = PreviewTextEditor.makeEditor(model: m), v = e.textView,
            thickDashed = NSUnderlineStyle([.thick, .patternDash]).rawValue
        #expect(
            v.textStorage!.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                == MixPalette.colour(forMaterialAt: 0))
        #expect(
            v.textStorage!.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? NSColor
                == MixPalette.colour(forMaterialAt: 1))
        #expect(v.textStorage!.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? NSColor == .textColor)
        #expect(v.textStorage!.attribute(.backgroundColor, at: 2, effectiveRange: nil) != nil)
        #expect(v.textStorage!.attribute(.underlineStyle, at: 2, effectiveRange: nil) as? Int == thickDashed)
        #expect(
            v.textStorage!.attribute(.underlineColor, at: 2, effectiveRange: nil) as? NSColor
                == MixPalette.missingUnderline)
        // Covered runs carry their font's thin attribution underline in its colour (#1 solid, #2 double); the missing
        // run keeps the thick dashed missing underline instead (missing wins).
        for index in [0, 1] {
            let token = MixPalette.attributionToken(forMaterialAt: index)
            #expect(
                v.textStorage!.attribute(.underlineStyle, at: index, effectiveRange: nil) as? Int
                    == token.underlineStyle.rawValue)
            #expect(
                v.textStorage!.attribute(.underlineColor, at: index, effectiveRange: nil) as? NSColor
                    == MixPalette.colour(forMaterialAt: index))
        }
        m.colourByFont = false; e.coordinator.refresh()
        #expect(
            (0..<3).allSatisfy {
                v.textStorage!.attribute(.foregroundColor, at: $0, effectiveRange: nil) as? NSColor == .textColor
            })
        #expect(v.textStorage!.attribute(.underlineStyle, at: 2, effectiveRange: nil) as? Int == thickDashed)
        #expect(
            v.textStorage!.attribute(.underlineColor, at: 2, effectiveRange: nil) as? NSColor
                == MixPalette.missingUnderline)
        #expect(
            [0, 1].allSatisfy {
                v.textStorage!.attribute(.underlineStyle, at: $0, effectiveRange: nil) == nil
                    && v.textStorage!.attribute(.underlineColor, at: $0, effectiveRange: nil) == nil
            })
        m.colourByFont = true;
        m.builtFont = .init(url: URL(fileURLWithPath: f.a.path), displayName: "built", spec: m.recipe.forgeSpec());
        e.coordinator.refresh()
        #expect(
            (0..<3).allSatisfy {
                v.textStorage!.attribute(.foregroundColor, at: $0, effectiveRange: nil) as? NSColor == .textColor
            })
    }
    @Test func missingUnderlineReachesEveryStylingPath() throws {
        // Every path that writes run attributes must carry the thick dashed missing underline: the first full
        // restyle, an edit, the size-only and colour-only reapply fast paths, mode changes, and built mode's
        // size-only path. Covered runs never get it: they have no underline, or their font's thin attribution
        // pattern while Colour by Font colours a mix. The typing attributes (font #1's) never get it either.
        let f = try PreviewFixtureFonts(), m = f.model([f.a, f.b], text: "a한\nb漢"),
            e = PreviewTextEditor.makeEditor(model: m), v = e.textView, styler = try #require(e.coordinator.styler),
            thickDashed = NSUnderlineStyle([.thick, .patternDash]).rawValue
        func expectMissing(at missing: Set<Int>, _ path: String) {
            let storage = v.textStorage!
            let attributedFonts = styler.configuration.colourByFont ? styler.configuration.mix?.fonts.count ?? 0 : 0
            for index in 0..<storage.length {
                let style = storage.attribute(.underlineStyle, at: index, effectiveRange: nil) as? Int,
                    colour = storage.attribute(.underlineColor, at: index, effectiveRange: nil) as? NSColor,
                    fill = storage.attribute(.backgroundColor, at: index, effectiveRange: nil) as? NSColor,
                    foreground = storage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
                if missing.contains(index) {
                    #expect(style == thickDashed, "\(path), index \(index)")
                    #expect(colour == MixPalette.missingUnderline, "\(path), index \(index)")
                    #expect(fill == MixPalette.missingBackground, "\(path), index \(index)")
                } else if let font = (0..<attributedFonts).first(where: {
                    MixPalette.colour(forMaterialAt: $0) == foreground
                }) {
                    let token = MixPalette.attributionToken(forMaterialAt: font)
                    #expect(style == token.underlineStyle.rawValue && style != thickDashed, "\(path), index \(index)")
                    #expect(colour == foreground && fill == nil, "\(path), index \(index)")
                } else {
                    #expect(style == nil && colour == nil && fill == nil, "\(path), index \(index)")
                }
            }
            let typing = v.typingAttributes[.underlineStyle] as? Int
            #expect(typing != thickDashed, "\(path)")
            let firstPattern = MixPalette.attributionToken(forMaterialAt: 0).underlineStyle.rawValue
            #expect(typing == (attributedFonts > 0 ? firstPattern : nil), "\(path)")
        }
        expectMissing(at: [1], "full restyle")
        v.insertText("한", replacementRange: NSRange(location: 3, length: 0))  // "a한\n한b漢"
        expectMissing(at: [1, 3], "edit")
        var runs = styler.runComputeCount
        m.previewPointSize = 20; e.coordinator.refresh()
        #expect(styler.runComputeCount == runs && CTFontGetSize(previewFont(v, at: 3)) == 20)
        expectMissing(at: [1, 3], "size-only")
        m.colourByFont = true; e.coordinator.refresh()
        #expect(styler.runComputeCount == runs)
        #expect(
            v.textStorage!.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                == MixPalette.colour(forMaterialAt: 0))
        expectMissing(at: [1, 3], "colour-only")
        m.builtFont = .init(url: URL(fileURLWithPath: f.a.path), displayName: "built", spec: m.recipe.forgeSpec())
        e.coordinator.refresh()
        expectMissing(at: [1, 3, 5], "built")
        runs = styler.runComputeCount
        m.previewPointSize = 24; e.coordinator.refresh()
        #expect(styler.runComputeCount == runs && CTFontGetSize(previewFont(v, at: 3)) == 24)
        expectMissing(at: [1, 3, 5], "built size-only")
        m.builtFont = nil; e.coordinator.refresh()
        expectMissing(at: [1, 3], "back to the mix")
    }
    @Test("CATALOG-4: built font draws its file, not a registered namesake")
    func builtFontDrawsTheFileNotASameNamedRegisteredFont() throws {
        let f = try PreviewFixtureFonts(), url = URL(fileURLWithPath: f.a.path),
            copy = f.root.appending(path: "same-name.ttf")
        try FileManager.default.copyItem(at: url, to: copy)
        #expect(CTFontManagerRegisterFontsForURL(copy as CFURL, .process, nil));
        defer { CTFontManagerUnregisterFontsForURL(copy as CFURL, .process, nil) }
        let m = f.model([f.a], text: "abc");
        m.builtFont = .init(url: url, displayName: f.a.displayName, spec: m.recipe.forgeSpec())
        let e = PreviewTextEditor.makeEditor(model: m)
        #expect(RunInspector.runs(of: e.textView.textStorage!).allSatisfy { $0.fileURL?.path == url.path })
    }
    @Test("NATIVE-M1: runs use CoreText without fallback") func nativeM1RunsAreCoreTextWithoutFallback() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.a], text: "ab 漢 →"),
            e = PreviewTextEditor.makeEditor(model: m)
        let first = RunInspector.runs(of: e.textView.textStorage!)
        #expect(
            first.map(\.range) == [
                NSRange(location: 0, length: 3), NSRange(location: 3, length: 1), NSRange(location: 4, length: 1),
                NSRange(location: 5, length: 1),
            ])
        #expect(
            first.enumerated().allSatisfy {
                $0.offset % 2 == 0
                    ? $0.element.fileURL?.path == f.a.path : $0.element.fileURL?.lastPathComponent == "LastResort.otf"
            })
        m.edit { $0.add(f.b) }; e.coordinator.refresh()
        let second = RunInspector.runs(of: e.textView.textStorage!)
        #expect(
            second.allSatisfy {
                [f.a.path, f.b.path, "/System/Library/Fonts/LastResort.otf"].contains($0.fileURL?.path ?? "")
            })
        #expect(
            second.filter { $0.fileURL?.lastPathComponent == "LastResort.otf" }.map(\.range) == [
                NSRange(location: 5, length: 1)
            ])
    }
    @Test("NATIVE-M1: built font matches CoreText Arabic shaping") func nativeM1BuiltFontMatchesCoreTextShaping() throws
    {
        let f = try PreviewFixtureFonts(), text = "بغداد"
        for face in [f.r, f.r0] {
            let m = f.model([face], text: text), url = URL(fileURLWithPath: face.path)
            m.builtFont = .init(url: url, displayName: face.displayName, spec: m.recipe.forgeSpec())
            let e = PreviewTextEditor.makeEditor(model: m)
            let descriptor = try #require(
                (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor])?.first)
            let font = CTFontCreateWithFontDescriptor(descriptor, 30, nil),
                reference = NSAttributedString(string: text, attributes: [.font: font])
            let actual = RunInspector.runs(of: e.textView.textStorage!).flatMap(\.glyphs),
                expected = RunInspector.runs(of: reference).flatMap(\.glyphs)
            #expect(actual == expected)
            var chars = Array(text.utf16), nominal = [CGGlyph](repeating: 0, count: chars.count)
            CTFontGetGlyphsForCharacters(font, &chars, &nominal, chars.count)
            var presentationChars = (0xFE8D...0xFED0).map(UInt16.init),
                presentation = [CGGlyph](repeating: 0, count: presentationChars.count)
            CTFontGetGlyphsForCharacters(font, &presentationChars, &presentation, presentationChars.count)
            if face.path == f.r.path {
                #expect(actual == Array(nominal.reversed()) && Set(actual).isDisjoint(with: presentation))
            } else {
                #expect(!Set(actual).isDisjoint(with: presentation))
            }
        }
    }
    @Test func rtlParagraphsUseNaturalDirection() throws {
        let f = try PreviewFixtureFonts(), m = f.model([f.r0], text: "abc\nمرحبا"),
            e = PreviewTextEditor.makeEditor(model: m)
        let paragraph = try #require(
            e.textView.textStorage!.attribute(.paragraphStyle, at: 4, effectiveRange: nil) as? NSParagraphStyle)
        #expect(paragraph.baseWritingDirection == .natural && paragraph.alignment == .natural)
        let line = CTLineCreateWithAttributedString(
            e.textView.textStorage!.attributedSubstring(from: NSRange(location: 4, length: 5)))
        #expect((CTLineGetGlyphRuns(line) as! [CTRun]).allSatisfy { CTRunGetStatus($0).contains(.rightToLeft) })
    }
    @Test func lineHeightComesFromTheBaseFont() throws {
        let f = try PreviewFixtureFonts(), mix = Mix(fonts: [.init(face: f.a), .init(face: f.b, scale: 0.8)])
        let (m, v, c) = f.styled(mix, text: "a漢")
        for base in [0, 1] {
            m.trial = PreviewTrial(mix: Mix(fonts: mix.fonts, baseIndex: base), banner: ""); c.refresh()
            let font = previewFont(v, at: base),
                expected = CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)
            let layout = try #require(v.textLayoutManager),
                range = try #require(layout.textContentManager?.documentRange)
            layout.ensureLayout(for: range)
            var heights: [CGFloat] = []
            layout.enumerateTextLayoutFragments(from: range.location, options: [.ensuresLayout]) { fragment in
                heights += fragment.textLineFragments.map(\.typographicBounds.height); return true
            }
            #expect(!heights.isEmpty && heights.allSatisfy { abs($0 - expected) <= 0.5 })
        }
    }
    @Test func emptyRecipeDrawsAFaintPlaceholderFont() throws {
        let f = try PreviewFixtureFonts(), m = f.model([], text: "abc 漢\n𠀀"),
            e = PreviewTextEditor.makeEditor(model: m), v = e.textView
        #expect(m.previewConfiguration.missingScalars(in: v.string).isEmpty)
        for index in 0..<v.textStorage!.length {
            #expect(
                v.textStorage!.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
                    == MixPalette.placeholderText)
            #expect(v.textStorage!.attribute(.backgroundColor, at: index, effectiveRange: nil) == nil)
            #expect(v.textStorage!.attribute(.underlineStyle, at: index, effectiveRange: nil) == nil)
            #expect(v.textStorage!.attribute(.underlineColor, at: index, effectiveRange: nil) == nil)
            #expect(CTFontGetSize(previewFont(v, at: index)) == 30)
        }
        m.previewPointSize = 12; e.coordinator.refresh();
        #expect(CTFontGetSize(previewFont(v, at: 0)) == 12 && v.textLayoutManager != nil)
        // The size-only path reapplies the .empty attributes over the cached runs, and a colour-only change returns
        // early, so both keep the placeholder colour.
        m.colourByFont = true; e.coordinator.refresh()
        for index in 0..<v.textStorage!.length {
            #expect(
                v.textStorage!.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
                    == MixPalette.placeholderText)
            #expect(v.textStorage!.attribute(.backgroundColor, at: index, effectiveRange: nil) == nil)
            #expect(v.textStorage!.attribute(.underlineStyle, at: index, effectiveRange: nil) == nil)
            #expect(v.textStorage!.attribute(.underlineColor, at: index, effectiveRange: nil) == nil)
            #expect(CTFontGetSize(previewFont(v, at: index)) == 12)
        }
    }
    @Test func colourTogglePreservesSourcesAndRuns() throws {
        let f = try PreviewFixtureFonts()
        let spy = CountingFontRenderer()
        let m = f.model([f.a, f.b], text: "a漢한\nb漢a", renderer: spy)
        let e = PreviewTextEditor.makeEditor(model: m, recordHistory: true)
        let styler = e.coordinator.styler!
        let v = e.textView

        spy.resetCounts()
        let beforeRebuild = styler.fontRebuildCount
        let beforeLookup = styler.sourceLookupCount
        let beforeClear = styler.sourceCacheClearCount
        let beforeRuns = styler.runComputeCount

        for enabled in [true, false, true] {
            m.colourByFont = enabled
            e.coordinator.refresh()
        }

        // Colour-only toggles on a mix update only display attributes; fonts, sources and runs are kept.
        #expect(styler.fontRebuildCount == beforeRebuild && spy.totalFontLoads == 0)
        #expect(styler.sourceLookupCount == beforeLookup)
        #expect(styler.sourceCacheClearCount == beforeClear)
        #expect(styler.runComputeCount == beforeRuns)
        #expect(
            v.textStorage!.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                == MixPalette.colour(forMaterialAt: 0))
        #expect(
            v.textStorage!.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? NSColor
                == MixPalette.colour(forMaterialAt: 1))
        #expect(v.textStorage!.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? NSColor == .textColor)

        // Built mode returns early on colour-only toggle without touching fonts or storage.
        m.builtFont = .init(url: URL(fileURLWithPath: f.a.path), displayName: "built", spec: m.recipe.forgeSpec())
        e.coordinator.refresh()
        spy.resetCounts()
        styler.resetRestyleLog()
        let builtRebuild = styler.fontRebuildCount
        let builtRuns = styler.runComputeCount
        m.colourByFont = false
        e.coordinator.refresh()
        #expect(spy.totalFontLoads == 0)
        #expect(styler.fontRebuildCount == builtRebuild)
        #expect(styler.runComputeCount == builtRuns)
        #expect(styler.restyledRanges.isEmpty)

        // Empty mode also returns early on colour-only toggle.
        let emptyModel = f.model([], text: "abc", renderer: spy)
        let emptyEditor = PreviewTextEditor.makeEditor(model: emptyModel, recordHistory: true)
        let emptyStyler = emptyEditor.coordinator.styler!
        spy.resetCounts()
        emptyStyler.resetRestyleLog()
        let emptyRebuild = emptyStyler.fontRebuildCount
        let emptyRuns = emptyStyler.runComputeCount
        emptyModel.colourByFont = true
        emptyEditor.coordinator.refresh()
        #expect(spy.totalFontLoads == 0)
        #expect(emptyStyler.fontRebuildCount == emptyRebuild)
        #expect(emptyStyler.runComputeCount == emptyRuns)
        #expect(emptyStyler.restyledRanges.isEmpty)
    }
    @Test func pointSizeDragKeepsSourcesAndRunsAndMatchesAFreshRebuild() throws {
        let f = try PreviewFixtureFonts()
        let spy = CountingFontRenderer()
        let mix = Mix(fonts: [
            .init(face: f.v, weight: 700),
            .init(face: f.b, scale: 0.8),
            .init(face: f.a, weight: 700),
        ])
        let text = "ab漢c한"
        let m = f.model([], text: text, renderer: spy)
        m.trial = PreviewTrial(mix: mix, banner: "test")
        m.previewPointSize = 30
        m.colourByFont = true
        let e = PreviewTextEditor.makeEditor(model: m)
        let styler = e.coordinator.styler!

        let beforeRebuild = styler.fontRebuildCount
        let beforeLookup = styler.sourceLookupCount
        let beforeClear = styler.sourceCacheClearCount
        let beforeRuns = styler.runComputeCount

        let steps = [10, 14, 24, 48, 72, 96, 48]
        for size in steps {
            m.previewPointSize = size
            e.coordinator.refresh()
        }

        #expect(styler.fontRebuildCount == beforeRebuild + steps.count)
        #expect(styler.sourceLookupCount == beforeLookup)
        #expect(styler.sourceCacheClearCount == beforeClear)
        #expect(styler.runComputeCount == beforeRuns)

        let fresh = f.styled(mix, text: text, size: 48, colour: true)
        let actualStorage = try #require(e.textView.textStorage)
        let expectedStorage = try #require(fresh.1.textStorage)
        #expect(actualStorage.length == expectedStorage.length)

        for index in 0..<actualStorage.length {
            let actual = actualStorage.attributes(at: index, effectiveRange: nil)
            let expected = expectedStorage.attributes(at: index, effectiveRange: nil)
            let actualFont = previewFont(e.textView, at: index)
            let expectedFont = previewFont(fresh.1, at: index)
            #expect(CTFontGetSize(actualFont) == CTFontGetSize(expectedFont))
            #expect(previewURL(actualFont) == previewURL(expectedFont))
            #expect(
                (CTFontCopyVariation(actualFont) as? [NSNumber: NSNumber])
                    == (CTFontCopyVariation(expectedFont) as? [NSNumber: NSNumber]))
            #expect(
                (CTFontCopyAttribute(actualFont, kCTFontOpticalSizeAttribute) as? String)
                    == (CTFontCopyAttribute(expectedFont, kCTFontOpticalSizeAttribute) as? String))
            let actualParagraph = try #require(actual[.paragraphStyle] as? NSParagraphStyle)
            let expectedParagraph = try #require(expected[.paragraphStyle] as? NSParagraphStyle)
            #expect(abs(actualParagraph.minimumLineHeight - expectedParagraph.minimumLineHeight) < 0.0001)
            #expect(abs(actualParagraph.maximumLineHeight - expectedParagraph.maximumLineHeight) < 0.0001)
            #expect((actual[.strokeWidth] as? Double) == (expected[.strokeWidth] as? Double))
            #expect((actual[.strokeColor] as? NSColor) == (expected[.strokeColor] as? NSColor))
            #expect(abs((actual[.kern] as? Double ?? 0) - (expected[.kern] as? Double ?? 0)) < 0.0001)
            #expect((actual[.foregroundColor] as? NSColor) == (expected[.foregroundColor] as? NSColor))
            #expect((actual[.backgroundColor] as? NSColor) == (expected[.backgroundColor] as? NSColor))
            #expect((actual[.underlineStyle] as? Int) == (expected[.underlineStyle] as? Int))
            #expect((actual[.underlineColor] as? NSColor) == (expected[.underlineColor] as? NSColor))
        }

        // Built mode point-size drag keeps its runs too and matches the fresh size.
        let builtModel = f.model([f.a], text: "abc", renderer: spy)
        builtModel.builtFont = .init(
            url: URL(fileURLWithPath: f.a.path), displayName: f.a.displayName, spec: builtModel.recipe.forgeSpec())
        let builtEditor = PreviewTextEditor.makeEditor(model: builtModel)
        let builtRuns = builtEditor.coordinator.styler.runComputeCount
        builtModel.previewPointSize = 64
        builtEditor.coordinator.refresh()
        #expect(builtEditor.coordinator.styler.runComputeCount == builtRuns)
        #expect(CTFontGetSize(previewFont(builtEditor.textView, at: 0)) == 64)
        #expect(previewURL(previewFont(builtEditor.textView, at: 0))?.path == f.a.path)
    }
    @Test func splittingAParagraphImmediatelyRestylesItsLeadingSpace() throws {
        let f = try PreviewFixtureFonts()
        let model = f.model([f.a, f.b], text: "a 漢")
        model.colourByFont = true
        let editor = PreviewTextEditor.makeEditor(model: model)
        let view = editor.textView
        let storage = try #require(view.textStorage)
        view.insertText("\n", replacementRange: NSRange(location: 1, length: 0))
        #expect(view.string == "a\n 漢")
        #expect(previewURL(previewFont(view, at: 1))?.path == f.a.path)
        #expect(previewURL(previewFont(view, at: 2))?.path == f.b.path)
        let ax = try #require(view.accessibilityAttributedString(for: NSRange(location: 2, length: 1)))
        let tip = try #require(ax.attribute(.toolTip, at: 0, effectiveRange: nil) as? String)
        #expect(storage.attribute(.toolTip, at: 2, effectiveRange: nil) as? String == tip)
        let runs = editor.coordinator.styler.runComputeCount
        model.previewPointSize += 1
        editor.coordinator.refresh()
        #expect(editor.coordinator.styler.runComputeCount == runs)
        #expect(previewURL(previewFont(view, at: 2))?.path == f.b.path)
        view.undoManager?.undo()
        #expect(view.string == "a 漢" && previewURL(previewFont(view, at: 1))?.path == f.a.path)
    }
    @Test func incrementalEditsKeepCachedRunsConsistentAcrossDisplayChanges() throws {
        let f = try PreviewFixtureFonts()
        let m = f.model([f.a, f.b], text: "a\n漢\nbc")
        let e = PreviewTextEditor.makeEditor(model: m)
        let v = e.textView
        let styler = e.coordinator.styler!
        let edits: [(String, NSRange)] = [
            ("", NSRange(location: 4, length: 2)),  // delete at the end after a line break: "a\n漢\n"
            ("c漢c", NSRange(location: 4, length: 0)),  // append at the end: "a\n漢\nc漢c"
            ("\n", NSRange(location: 5, length: 0)),  // Return splits a paragraph: "a\n漢\nc\n漢c"
            ("", NSRange(location: 2, length: 2)),  // delete a middle paragraph: "a\nc\n漢c"
            ("", NSRange(location: 5, length: 1)),  // delete at the end inside a paragraph: "a\nc\n漢"
            ("漢", NSRange(location: 0, length: 1)),  // edit the first paragraph: "漢\nc\n漢"
        ]
        for (step, (text, range)) in edits.enumerated() {
            v.insertText(text, replacementRange: range)
            let runs = styler.runComputeCount
            m.colourByFont.toggle()
            m.previewPointSize = 20 + step
            e.coordinator.refresh()
            // The display change reapplied the spliced cache instead of falling back to a full restyle.
            #expect(styler.runComputeCount == runs, "step \(step)")

            let expectedModel = f.model([f.a, f.b], text: v.string)
            expectedModel.colourByFont = m.colourByFont
            expectedModel.previewPointSize = m.previewPointSize
            let expectedEditor = PreviewTextEditor.makeEditor(model: expectedModel)
            let actualStorage = try #require(v.textStorage)
            let expectedStorage = try #require(expectedEditor.textView.textStorage)
            #expect(actualStorage.length == expectedStorage.length, "step \(step)")
            for index in 0..<min(actualStorage.length, expectedStorage.length) {
                let actualFont = previewFont(v, at: index)
                let expectedFont = previewFont(expectedEditor.textView, at: index)
                #expect(previewURL(actualFont) == previewURL(expectedFont), "step \(step), index \(index)")
                #expect(CTFontGetSize(actualFont) == CTFontGetSize(expectedFont), "step \(step), index \(index)")
                #expect(
                    (actualStorage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor)
                        == (expectedStorage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor),
                    "step \(step), index \(index)")
                #expect(
                    (actualStorage.attribute(.backgroundColor, at: index, effectiveRange: nil) as? NSColor)
                        == (expectedStorage.attribute(.backgroundColor, at: index, effectiveRange: nil) as? NSColor),
                    "step \(step), index \(index)")
                #expect(
                    (actualStorage.attribute(.underlineStyle, at: index, effectiveRange: nil) as? Int)
                        == (expectedStorage.attribute(.underlineStyle, at: index, effectiveRange: nil) as? Int),
                    "step \(step), index \(index)")
                #expect(
                    (actualStorage.attribute(.underlineColor, at: index, effectiveRange: nil) as? NSColor)
                        == (expectedStorage.attribute(.underlineColor, at: index, effectiveRange: nil) as? NSColor),
                    "step \(step), index \(index)")
            }
        }
        #expect(v.string == "漢\nc\n漢" && m.recipe.sampleText == v.string)
    }
    @Test func roundTripZoomRevalidatesBuiltOutputAndCoverage() async throws {
        let f = try PreviewFixtureFonts()
        let m = f.model([f.a, f.b], text: "a漢Ω")
        let output = f.root.appending(path: "Built.ttf")
        let first = try Data(contentsOf: URL(fileURLWithPath: f.a.path))
        let second = try Data(contentsOf: URL(fileURLWithPath: f.c.path))
        try first.write(to: output, options: .atomic)
        m.builtFont = .init(url: output, displayName: "Built", spec: m.recipe.forgeSpec())
        let e = PreviewTextEditor.makeEditor(model: m)
        let styler = try #require(e.coordinator.styler)
        let size = m.previewPointSize
        let initial = styler.fontRebuildCount
        #expect(styler.configuration.isBuilt)
        #expect(styler.configuration.source(of: "Ω") == nil)
        #expect(previewURL(previewFont(e.textView, at: 0))?.path == output.path)

        e.textView.onZoom(size + 1)
        e.textView.onZoom(size)
        await e.coordinator.pointSizeRefreshTask?.value
        #expect(styler.fontRebuildCount == initial)

        // Identical coverage and URL still need a new font after atomic replacement.
        e.textView.onZoom(size + 1)
        try first.write(to: output, options: .atomic)
        e.textView.onZoom(size)
        await e.coordinator.pointSizeRefreshTask?.value
        #expect(styler.fontRebuildCount == initial + 1)

        e.textView.onZoom(size + 1)
        try second.write(to: output, options: .atomic)
        e.textView.onZoom(size)
        await e.coordinator.pointSizeRefreshTask?.value
        #expect(styler.configuration.isBuilt)
        #expect(styler.configuration.source(of: "Ω") == 0)
        #expect(m.previewConfiguration.missingScalars(in: e.textView.string) == ["漢"])
        #expect(e.textView.textStorage?.attribute(.backgroundColor, at: 2, effectiveRange: nil) == nil)

        e.textView.onZoom(size + 1)
        try FileManager.default.removeItem(at: output)
        e.textView.onZoom(size)
        await e.coordinator.pointSizeRefreshTask?.value
        #expect(!styler.configuration.isBuilt)
        #expect(previewURL(previewFont(e.textView, at: 1))?.path == f.b.path)

        e.textView.onZoom(size + 1)
        try first.write(to: output, options: .atomic)
        e.textView.onZoom(size)
        await e.coordinator.pointSizeRefreshTask?.value
        #expect(styler.configuration.isBuilt)
        #expect(styler.configuration.source(of: "Ω") == nil)
        #expect(previewURL(previewFont(e.textView, at: 1))?.path == output.path)
    }
    @Test(arguments: [false, true])
    func roundTripZoomDetectsRemovedMaterialWithoutRebuildingCurrentFonts(replaceSample: Bool) async throws {
        let f = try PreviewFixtureFonts()
        let m = f.model([f.a, f.b], text: "a漢")
        let e = PreviewTextEditor.makeEditor(model: m)
        let styler = try #require(e.coordinator.styler)
        let initial = styler.fontRebuildCount
        let size = m.previewPointSize

        e.textView.onZoom(size + 1)
        e.textView.onZoom(size)
        await e.coordinator.pointSizeRefreshTask?.value
        #expect(styler.fontRebuildCount == initial)
        #expect(previewURL(previewFont(e.textView, at: 1))?.path == f.b.path)

        e.textView.onZoom(size + 1)
        try FileManager.default.removeItem(atPath: f.b.path)
        e.textView.onZoom(size)
        if replaceSample {
            m.recipe.setSampleText("a漢a")
            e.coordinator.refreshFromViewUpdate()
            #expect(e.textView.string == "a漢a")
        }
        await e.coordinator.pointSizeRefreshTask?.value
        #expect(styler.fontRebuildCount == initial + 1)
        #expect(previewURL(previewFont(e.textView, at: 1))?.lastPathComponent == "LastResort.otf")
        #expect(previewURL(previewFont(e.textView, at: 0))?.path == f.a.path)
    }
    @Test(arguments: [true, false])
    func removedMaterialIsDetectedOnColourToggleOrReturnToCachedSize(colourOnly: Bool) throws {
        let f = try PreviewFixtureFonts()
        let m = f.model([f.a, f.b], text: "a漢")
        let e = PreviewTextEditor.makeEditor(model: m)
        #expect(previewURL(previewFont(e.textView, at: 1))?.path == f.b.path)
        let originalSize = m.previewPointSize
        if !colourOnly {
            m.previewPointSize = originalSize + 1
            e.coordinator.refresh()
        }
        let url = URL(fileURLWithPath: f.b.path)
        let data = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        if colourOnly {
            m.colourByFont.toggle()
        } else {
            m.previewPointSize = originalSize
        }
        e.coordinator.refresh()
        // Like a full rebuild, a vanished material becomes a LastResort box rather than its stale CTFont.
        #expect(previewURL(previewFont(e.textView, at: 1))?.lastPathComponent == "LastResort.otf")
        #expect(CTFontGetSize(previewFont(e.textView, at: 1)) == CGFloat(originalSize))
        #expect(previewURL(previewFont(e.textView, at: 0))?.path == f.a.path)
        try data.write(to: url, options: .atomic)
        m.colourByFont.toggle()
        e.coordinator.refresh()
        #expect(previewURL(previewFont(e.textView, at: 1))?.path == f.b.path)
    }
    @Test func scaleAndWeightEditsKeepRoutingCachesAndMatchAFreshRebuild() throws {
        let f = try PreviewFixtureFonts()
        let spy = CountingFontRenderer()
        let text = "ab漢c한"
        let m = f.model([f.a, f.b, f.v], text: text, renderer: spy)
        m.colourByFont = true
        let e = PreviewTextEditor.makeEditor(model: m)
        let styler = try #require(e.coordinator.styler)
        _ = m.missingNote(for: m.previewConfiguration)

        let beforeClear = styler.sourceCacheClearCount
        let beforeLookup = styler.sourceLookupCount
        let beforeRuns = styler.runComputeCount
        let beforeMissing = m.missingNoteEvalCount

        m.edit { recipe in
            recipe.setAdjustments(for: f.a.key, weight: 700, scale: 1.2)
            recipe.setAdjustments(for: f.b.key, weight: nil, scale: 0.85)
        }
        e.coordinator.refresh()
        _ = m.missingNote(for: m.previewConfiguration)

        #expect(styler.sourceCacheClearCount == beforeClear)
        #expect(styler.sourceLookupCount == beforeLookup)
        #expect(styler.runComputeCount == beforeRuns)
        #expect(m.missingNoteEvalCount == beforeMissing)

        let fresh = f.styled(m.recipe.mix(), text: text, size: m.previewPointSize, colour: m.colourByFont)
        let actualStorage = try #require(e.textView.textStorage)
        let expectedStorage = try #require(fresh.1.textStorage)
        #expect(actualStorage.length == expectedStorage.length)

        for index in 0..<actualStorage.length {
            let actual = actualStorage.attributes(at: index, effectiveRange: nil)
            let expected = expectedStorage.attributes(at: index, effectiveRange: nil)
            let actualFont = previewFont(e.textView, at: index)
            let expectedFont = previewFont(fresh.1, at: index)
            #expect(CTFontGetSize(actualFont) == CTFontGetSize(expectedFont))
            #expect(previewURL(actualFont) == previewURL(expectedFont))
            let actualParagraph = try #require(actual[.paragraphStyle] as? NSParagraphStyle)
            let expectedParagraph = try #require(expected[.paragraphStyle] as? NSParagraphStyle)
            #expect(abs(actualParagraph.minimumLineHeight - expectedParagraph.minimumLineHeight) < 0.0001)
            #expect(abs(actualParagraph.maximumLineHeight - expectedParagraph.maximumLineHeight) < 0.0001)
            #expect((actual[.strokeWidth] as? Double) == (expected[.strokeWidth] as? Double))
            #expect((actual[.strokeColor] as? NSColor) == (expected[.strokeColor] as? NSColor))
            #expect(abs((actual[.kern] as? Double ?? 0) - (expected[.kern] as? Double ?? 0)) < 0.0001)
            #expect((actual[.foregroundColor] as? NSColor) == (expected[.foregroundColor] as? NSColor))
            #expect((actual[.backgroundColor] as? NSColor) == (expected[.backgroundColor] as? NSColor))
            #expect((actual[.underlineStyle] as? Int) == (expected[.underlineStyle] as? Int))
            #expect((actual[.underlineColor] as? NSColor) == (expected[.underlineColor] as? NSColor))
            #expect((actual[.toolTip] as? String) == (expected[.toolTip] as? String))
        }
    }
    @Test func colourToggleMatchesFreshRebuildIncludingSyntheticBoldAndMissingRuns() throws {
        let f = try PreviewFixtureFonts()
        let spy = CountingFontRenderer()
        let mix = Mix(fonts: [.init(face: f.a, weight: 700), .init(face: f.b)])
        let text = "a漢한"
        let m = f.model([], text: text, renderer: spy)
        m.trial = PreviewTrial(mix: mix, banner: "test")
        let e = PreviewTextEditor.makeEditor(model: m)
        let styler = try #require(e.coordinator.styler)

        spy.resetCounts()
        let beforeRebuild = styler.fontRebuildCount

        for enabled in [true, false, true] {
            m.colourByFont = enabled
            e.coordinator.refresh()

            #expect(styler.fontRebuildCount == beforeRebuild)
            #expect(spy.totalFontLoads == 0)

            let fresh = f.styled(mix, text: text, size: m.previewPointSize, colour: enabled)
            let actualStorage = try #require(e.textView.textStorage)
            let expectedStorage = try #require(fresh.1.textStorage)
            #expect(actualStorage.length == expectedStorage.length)

            for index in 0..<actualStorage.length {
                let actual = actualStorage.attributes(at: index, effectiveRange: nil)
                let expected = expectedStorage.attributes(at: index, effectiveRange: nil)
                let actualFont = previewFont(e.textView, at: index)
                let expectedFont = previewFont(fresh.1, at: index)
                #expect(CTFontGetSize(actualFont) == CTFontGetSize(expectedFont))
                #expect(previewURL(actualFont) == previewURL(expectedFont))
                #expect((actual[.strokeWidth] as? Double) == (expected[.strokeWidth] as? Double))
                #expect((actual[.strokeColor] as? NSColor) == (expected[.strokeColor] as? NSColor))
                #expect(abs((actual[.kern] as? Double ?? 0) - (expected[.kern] as? Double ?? 0)) < 0.0001)
                #expect((actual[.foregroundColor] as? NSColor) == (expected[.foregroundColor] as? NSColor))
                #expect((actual[.backgroundColor] as? NSColor) == (expected[.backgroundColor] as? NSColor))
                #expect((actual[.underlineStyle] as? Int) == (expected[.underlineStyle] as? Int))
                #expect((actual[.underlineColor] as? NSColor) == (expected[.underlineColor] as? NSColor))
                #expect((actual[.toolTip] as? String) == (expected[.toolTip] as? String))
            }
        }
    }
}
