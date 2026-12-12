import AppKit
import FPCore
import FPEngineClient
import FPMacServices
import Testing

@testable import FPAppUI

@MainActor struct SourceLintTests {
    struct LintRule {
        let id: String
        let pattern: Regex<AnyRegexOutput>
        let allowedFiles: Set<String>
        let positive: String
        let negative: String
    }
    static var rules: [LintRule] {
        get throws {
            [
                LintRule(
                    id: "L1",
                    pattern: try Regex(
                        #"\b(?:Text|Button|Label|Toggle|Picker|TextField|Section|Menu|Stepper|LabeledContent|Link|CommandMenu)\(\s*\"|\.(?:help|accessibilityLabel|accessibilityHint|accessibilityValue|alert|confirmationDialog)\(\s*\""#
                    ), allowedFiles: [], positive: #"Text("Hello")"#, negative: #"Text(verbatim: "data")"#),
                LintRule(
                    id: "L2",
                    pattern: try Regex(
                        #"NSLocalizedString\s*\(|String\s*\(\s*localized:(?!(?:\"(?:\\.|[^\"\\])*\"|[^\"()])*?\bbundle\s*:\s*\.module\b)"#
                    ), allowedFiles: [], positive: #"String(localized: "Hello", comment: "hello")"#,
                    negative: #"String(localized: "Hello", bundle: .module, comment: "hello")"#),
                LintRule(
                    id: "L4",
                    pattern: try Regex(
                        #"Image\s*\(\s*systemName:(?!(?:[^\n]*\n){0,3}[^\n]*\.(?:accessibilityLabel\s*\(|accessibilityHidden\s*\(\s*true\s*\)))"#
                    ), allowedFiles: ["Shared/Symbols.swift"], positive: #"Image(systemName: name)"#,
                    negative: #"Image(systemName: name).accessibilityHidden(true)"#),
                LintRule(
                    id: "L8",
                    pattern: try Regex(#"IconButton\s*\((?:\"(?:\\.|[^\"\\])*\"|[^\"()])*?\blabel\s*:\s*\"\""#),
                    allowedFiles: [], positive: #"IconButton(symbol: "xmark", label: "") {}"#,
                    negative: #"IconButton(symbol: "xmark", label: ShellText.dismiss) {}"#),
                LintRule(
                    id: "L9", pattern: try Regex(#"\bEnglishText\s*\.|\.englishText\b"#), allowedFiles: [],
                    positive: "EnglishText.groupLabel(.latin)", negative: "ModelText.groupLabel(.latin)"),
                LintRule(
                    id: "L10", pattern: try Regex(#"joined\(separator:\s*", "\)"#),
                    allowedFiles: ["SelfTest/SelfTestRunner.swift"], positive: #"names.joined(separator: ", ")"#,
                    negative: "names.joined(separator: ModelText.listSeparator)"),
                LintRule(
                    id: "L5", pattern: try Regex(#"NSCursor|\.pointerStyle\s*\("#), allowedFiles: [],
                    positive: "NSCursor.pointingHand", negative: "IconButton(symbol: name, label: label) {}"),
                LintRule(
                    id: "L6",
                    pattern: try Regex(
                        #"#[0-9A-Fa-f]{6}\b|0x[0-9A-Fa-f]{6}\b|\b(?:Color|NSColor)\s*\(\s*(?:red|srgbRed|calibratedRed)\s*:"#
                    ), allowedFiles: ["Editing/EditingShared.swift"], positive: "Color(red: 1, green: 0, blue: 0)",
                    negative: "Color.primary"),
                LintRule(
                    id: "L7",
                    pattern: try Regex(
                        #"NSFont\s*\(\s*name\s*:|Font\.custom\s*\(|CTFontCreateWithName|CTFontDescriptorCreateWithNameAndSize|CTFontDescriptorCreateMatchingFontDescriptor|NSFontDescriptor\s*\(\s*name\s*:"#
                    ), allowedFiles: [], positive: "CTFontCreateWithName(name, 14, nil)",
                    negative: "CTFontCreateWithFontDescriptor(descriptor, 14, nil)"),
                LintRule(
                    id: "L11",
                    pattern: try Regex(
                        #"(?:Image\s*\(\s*systemName:|\.labelStyle\s*\(\s*\.iconOnly\s*\))(?:[^\n]*\n){0,6}?[^\n]*?\.buttonStyle\s*\(\s*(?:\.borderless|BorderlessButtonStyle\s*\(\s*\))\s*\)"#
                    ), allowedFiles: ["Shared/Symbols.swift"],
                    positive: #"Button(action: {}) { Image(systemName: "plus") }.buttonStyle(.borderless)"#,
                    negative: #"Button(RecipeText.change) {}.buttonStyle(.borderless)"#),
                LintRule(
                    id: "L12",
                    pattern: try Regex(
                        #"\.(?:orange|red|green|systemGreen|systemOrange|systemRed|tertiary|tertiaryLabelColor)(?!\w)"#
                    ), allowedFiles: [], positive: ".foregroundStyle(.orange)",
                    negative: ".foregroundStyle(Color(nsColor: MixPalette.warningText))"),
                LintRule(
                    id: "L13", pattern: try Regex(#"\bProgressView\s*[({]"#),
                    allowedFiles: ["Shared/AccessibilityPrimitives.swift"], positive: "ProgressView(value: progress)",
                    negative:
                        "AccessibleProgressBar(value: progress, accessibilityLabel: label, accessibilityValue: value)"),
                // L14's pattern only finds `Text(`; `matches` reads the balanced call and its modifier chain.
                LintRule(
                    id: "L14", pattern: try Regex(#"\bText\s*\("#), allowedFiles: [],
                    positive: "Text(RecipeText.title).font(.headline)",
                    negative: "Text(RecipeText.title).font(.headline).accessibilityAddTraits(.isHeader)"),
                LintRule(
                    id: "L15", pattern: try Regex(#"\bannouncementRequested\b"#),
                    allowedFiles: ["Model/SystemActions.swift"],
                    positive: "NSAccessibility.post(element: app, notification: .announcementRequested)",
                    negative: "model.announcements.announce(message, priority: .medium, channel: .notice)"),
                LintRule(
                    id: "L16", pattern: try Regex(#"\.\s*system\s*\(\s*size\s*:"#),
                    allowedFiles: ["Shared/ScaledSystemFont.swift"],
                    positive: "Text(name).font(.system(size: 17))",
                    negative: "Text(name).font(.scaledSystem(size: familyNameSize))"),
                // L17's pattern only finds `Text(` / `TextField(`; `matches` reads the balanced call and its chain.
                LintRule(
                    id: "L17", pattern: try Regex(#"(?:^|[^\w])Text(?:Field)?\s*\("#), allowedFiles: [],
                    positive: "Text(value).monospacedDigit().frame(width: 42)",
                    negative:
                        "Text(value).monospacedDigit().frame(minWidth: sizeReadoutMinWidth, alignment: .trailing)"),
            ]
        }
    }
    @Test func patternsDetectTheirPositiveAndNegativeExamples() throws {
        for rule in try Self.rules {
            #expect(Self.matches(rule, text: rule.positive));
            #expect(!Self.matches(rule, text: rule.negative))
        }
        #expect(
            Self.withoutComments(#"let text = "https://example.com" // NSCursor"#)
                == #"let text = "https://example.com" "#)
        #expect(Self.withoutComments("/* NSCursor */ Color.primary") == " Color.primary")
    }
    @Test func shellUsesNativeCursorsColoursAndURLFonts() throws {
        var package = URL(fileURLWithPath: #filePath); for _ in 0..<3 { package.deleteLastPathComponent() }
        let sources = package.appending(path: "Sources/FPAppUI"),
            files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
        for case let url as URL in files where url.pathExtension == "swift" {
            let path = String(url.path.dropFirst(sources.path.count + 1)),
                text = Self.withoutComments(try String(contentsOf: url, encoding: .utf8))
            for rule in try Self.rules where !rule.allowedFiles.contains(path) {
                #expect(!Self.matches(rule, text: text), "\(rule.id): \(path)")
            }
        }
    }
    @Test func labelledImagesUseTheirContainingLabel() throws {
        let rule = try #require(Self.rules.first { $0.id == "L4" })
        #expect(!Self.matches(rule, text: #"Label(title: { Text(title) }, icon: { Image(systemName: name) })"#))
        #expect(!Self.matches(rule, text: #"Label { Text(title) } icon: { Image(systemName: name) }"#))
        #expect(
            Self.matches(
                rule, text: #"Label { Text(title) } icon: { Image(systemName: name) }; Image(systemName: other)"#))
        #expect(
            Self.matches(
                rule, text: "Image(systemName: name)\n.padding()\n.padding()\n.padding()\n.accessibilityHidden(true)"))
    }
    @Test func emptyIconLabelsCannotHideBehindNestedArguments() throws {
        let rule = try #require(Self.rules.first { $0.id == "L8" })
        #expect(Self.matches(rule, text: #"IconButton(symbol: chooseSymbol(), label: "") {}"#))
        #expect(!Self.matches(rule, text: #"IconButton(symbol: chooseSymbol(), label: ShellText.dismiss) {}"#))
        #expect(Self.matches(rule, text: #"IconMenu(symbol: chooseSymbol(), label: "") {}"#))
        #expect(!Self.matches(rule, text: #"IconMenu(symbol: chooseSymbol(), label: ShellText.dismiss) {}"#))
    }
    @Test func borderlessIconControlsMustUseSharedPrimitives() throws {
        let rule = try #require(Self.rules.first { $0.id == "L11" })
        #expect(Self.matches(rule, text: #"Button(action: {}) { Image(systemName: "plus") }.buttonStyle(.borderless)"#))
        #expect(
            Self.matches(
                rule, text: #"Menu {} label: { Image(systemName: "ellipsis.circle") }.buttonStyle(.borderless)"#))
        #expect(
            Self.matches(
                rule, text: #"Button(action: {}) { Image(systemName: "plus") }.buttonStyle(BorderlessButtonStyle())"#))
        #expect(!Self.matches(rule, text: #"IconButton(symbol: "plus", label: ShellText.dismiss) {}"#))
        #expect(!Self.matches(rule, text: #"IconMenu(symbol: "ellipsis.circle", label: ShellText.dismiss) {}"#))
        #expect(
            Self.matches(
                rule,
                text: "Menu {\n    actions\n} label: {\n    Image(systemName: \"ellipsis.circle\")\n}\n"
                    + ".menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden)"))
        #expect(
            Self.matches(
                rule, text: #"Button(title, systemImage: "plus") {}.labelStyle(.iconOnly).buttonStyle(.borderless)"#))
        #expect(!Self.matches(rule, text: #"Button(RecipeText.change) {}.buttonStyle(.link)"#))
        // Text-only borderless buttons have no icon primitive to move to, so L11 leaves them alone.
        #expect(!Self.matches(rule, text: #"Button(RecipeText.change) {}.buttonStyle(.borderless)"#))
    }
    @Test func semanticColoursUseMixPalette() throws {
        let rule = try #require(Self.rules.first { $0.id == "L12" })
        for forbidden in [
            ".foregroundStyle(.orange)", ".foregroundStyle(.red)", ".foregroundStyle(.green)",
            ".foregroundStyle(.tertiary)", "colour: .systemGreen", "colour: .systemOrange", "colour: .systemRed",
            "colour = .tertiaryLabelColor", ".foregroundStyle(Color.red.opacity(0.5))",
            ".foregroundStyle(.orange.opacity(0.8))", "NSColor.systemGreen.withAlphaComponent(0.5)",
            "isDimmed ? .tertiaryLabelColor : .labelColor",
        ] {
            #expect(Self.matches(rule, text: forbidden), "Expected L12 to reject: \(forbidden)")
        }
        for allowed in [
            ".foregroundStyle(Color(nsColor: MixPalette.warningText))",
            ".foregroundStyle(Color(nsColor: MixPalette.successText))",
            ".foregroundStyle(Color(nsColor: MixPalette.errorText))",
            ".foregroundStyle(Color(nsColor: MixPalette.placeholderText))",
            "colour = MixPalette.placeholderText",
            "family.unavailableReason != nil ? .tertiaryLabelColor : .labelColor",
            "family.unavailableReason != nil\n    ? .tertiaryLabelColor : selected ? .selected : .labelColor",
            "rgb.greenComponent", ".redacted(reason: .placeholder)",
        ] {
            #expect(!Self.matches(rule, text: allowed), "Expected L12 to allow: \(allowed)")
        }
    }
    @Test func rawProgressViewsAndUnmarkedHeadingsAreFlagged() throws {
        let progress = try #require(Self.rules.first { $0.id == "L13" })
        #expect(Self.matches(progress, text: "ProgressView(value: 0.5, total: 1.0)"))
        #expect(Self.matches(progress, text: "ProgressView { Text(title) }"))
        #expect(!Self.matches(progress, text: "ProgressViewStyle"))
        #expect(
            !Self.matches(
                progress,
                text: "AccessibleProgressBar(value: 0.5, total: 1.0, accessibilityLabel: l, accessibilityValue: v)"))

        let heading = try #require(Self.rules.first { $0.id == "L14" })
        #expect(Self.matches(heading, text: "Text(title).font(.title3.weight(.semibold))"))
        #expect(Self.matches(heading, text: "badge(1, filled: true); Text(title).font(.headline)"))
        #expect(Self.matches(heading, text: "Text(title)\n    .font(.headline)"))
        #expect(!Self.matches(heading, text: "Text(title).accessibilityAddTraits(.isHeader).font(.headline)"))
        #expect(
            !Self.matches(
                heading, text: "Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)"))
        #expect(
            !Self.matches(heading, text: "Text(title)\n    .font(.headline)\n    .accessibilityAddTraits(.isHeader)"))
        #expect(!Self.matches(heading, text: "SectionHeading(title, font: .title3.weight(.semibold))"))
        #expect(Self.matches(heading, text: "Text(\n    title\n).font(.headline)"))
        #expect(
            Self.matches(
                heading,
                text: "Text(a).font(.headline).accessibilityLabel(l); Text(b).accessibilityAddTraits(.isHeader)"
            ))
        #expect(
            !Self.matches(
                heading,
                text: "Text(title)\n    .font(.headline)\n    .padding()\n    .foregroundStyle(.secondary)\n"
                    + "    .accessibilityAddTraits(.isHeader)"))
        #expect(
            !Self.matches(
                heading, text: "Text(title).font(.headline).onTapGesture { act() }.accessibilityAddTraits(.isHeader)"))
        #expect(!Self.matches(heading, text: "Text(title).font(.body)\n.padding()\nText(other).font(.caption)"))
    }
    @Test func unscaledFontsAndFixedWidthTextControlsAreFlagged() throws {
        let systemSize = try #require(Self.rules.first { $0.id == "L16" })
        #expect(!systemSize.allowedFiles.contains("Shared/AccessibilityPrimitives.swift"))
        #expect(Self.matches(systemSize, text: "TextField(title, text: $draft).font(.system(size: 13))"))
        for forbidden in [
            "Text(name).font(.system(size: 17))",
            "font = .system(size: size)",
            "Font.system(size: 12, weight: .semibold)",
            ".font(.system( size: 14, design: .monospaced ))",
        ] {
            #expect(Self.matches(systemSize, text: forbidden), "Expected L16 to reject: \(forbidden)")
        }
        for allowed in [
            "Text(name).font(.scaledSystem(size: familyNameSize))",
            "font = .scaledSystem(size: size)",
            "Text(report).font(.system(.caption, design: .monospaced))",
            "Text(title).font(.title3.weight(.semibold))",
        ] {
            #expect(!Self.matches(systemSize, text: allowed), "Expected L16 to allow: \(allowed)")
        }

        let fixedWidth = try #require(Self.rules.first { $0.id == "L17" })
        for forbidden in [
            "Text(value).monospacedDigit().frame(width: 42)",
            "Text(value)\n    .font(.caption.weight(.semibold))\n    .frame(width: 22, height: 22)",
            "TextField(title, text: $draft)\n    .labelsHidden()\n    .frame(width: 52)",
            "TextField(value: $x, format: .number) { Text(title) }.frame(width: 60)",
            "Text(value).frame(height: 22, width: 42)",
            "SwiftUI.Text(value).frame(width: 42)",
            "SwiftUI.TextField(title, text: $draft).frame(width: 52)",
            "Text(value).alert(title, isPresented: $show) { actions } message: { message }.frame(width: 42)",
            "Text(value).alert(title, isPresented: $show)\n{ actions }\nmessage: { Text(details) }\n.frame(width: 42)",
        ] {
            #expect(Self.matches(fixedWidth, text: forbidden), "Expected L17 to reject: \(forbidden)")
        }
        for allowed in [
            "Text(value).monospacedDigit().frame(minWidth: sizeReadoutMinWidth, alignment: .trailing)",
            "TextField(title, text: $draft).frame(minWidth: fieldMinWidth, idealWidth: fieldMinWidth, maxWidth: 80)",
            "Text(title).frame(maxWidth: .infinity, alignment: .leading)",
            "Text(value).frame(minWidth: 22, minHeight: 22)",
            "Text(value).frame(minWidth: CGSize(width: 42, height: 22).width)",
            "MyTextField(title).frame(width: 42)",
            "Text(value).alert(title, isPresented: $show) { actions } message: { Circle().frame(width: 42) }",
            "Canvas { _, _ in }.frame(width: 18, height: 8)",
            "Slider(value: $v, in: 10...96).frame(width: 140)",
            "Color.clear.frame(width: 0, height: 0)",
            "Form { Text(title) }.formStyle(.grouped).frame(width: 480)",
            "Circle().fill(color).overlay(Circle().stroke(stroke, lineWidth: 1)).frame(width: size, height: size)",
            "AccessibleProgressBar(value: 0.5, total: 1, accessibilityLabel: l, accessibilityValue: v).frame(width: 120)",
        ] {
            #expect(!Self.matches(fixedWidth, text: allowed), "Expected L17 to allow: \(allowed)")
        }
    }
    static func matches(_ rule: LintRule, text: String) -> Bool {
        if rule.id == "L8" {
            let call = try! Regex(#"\bIcon(?:Button|Menu)\s*\("#)
            let label = try! Regex(#"\blabel\s*:\s*"""#)
            let chars = Array(text)
            return text.matches(of: call).contains { match in
                let start = text.distance(from: text.startIndex, to: match.range.upperBound) - 1
                var index = start, depth = 0, quoted = false, escaped = false
                repeat {
                    let ch = chars[index]
                    if quoted {
                        if escaped {
                            escaped = false
                        } else if ch == "\\" {
                            escaped = true
                        } else if ch == "\"" {
                            quoted = false
                        }
                    } else if ch == "\"" {
                        quoted = true
                    } else if ch == "(" {
                        depth += 1
                    } else if ch == ")" {
                        depth -= 1
                    }
                    index += 1
                } while index < chars.count && depth > 0
                return String(chars[start..<index]).firstMatch(of: label) != nil
            }
        }
        if rule.id == "L14" { return unmarkedHeading(in: text) }
        if rule.id == "L17" { return fixedWidthTextControl(in: text, pattern: rule.pattern) }
        let source =
            switch rule.id {
            case "L4": withoutLabelImages(text)
            case "L12": withoutDisabledRowTertiary(text)
            default: text
            }
        return source.firstMatch(of: rule.pattern) != nil
    }
    /// Disabled picker rows (`family.unavailableReason != nil`, not selectable) are inactive UI components, exempt
    /// under WCAG 1.4.3. Swift Regex's default `\b` follows UAX #29, which keeps `family.unavailableReason` and
    /// `red.opacity` together as one word, so L12 ends identifiers with `(?!\w)` instead.
    static func withoutDisabledRowTertiary(_ text: String) -> String {
        text.replacing(
            try! Regex(#"family\.unavailableReason\s*!=\s*nil\s*\?\s*\.tertiaryLabelColor(?!\w)"#), with: "")
    }
    /// A `Text(…)` whose modifier chain sets a heading font (`.headline`, `.title3…`) but not the `.isHeader` trait.
    /// The call and its chain are read as balanced brackets, so line wrapping and chain length don't matter.
    static func unmarkedHeading(in text: String) -> Bool {
        let chars = Array(text)
        let font = try! Regex(#"^\.\s*font\s*\(\s*\.(?:title3|headline)\b"#)
        let header = try! Regex(#"^\.\s*accessibilityAddTraits\s*\([^)]*\.isHeader\b"#)
        return text.matches(of: try! Regex(#"\bText\s*\("#)).contains { match in
            let chain = modifierChain(
                in: chars, after: text.distance(from: text.startIndex, to: match.range.upperBound) - 1)
            let isHeading = chain.contains { $0.firstMatch(of: font) != nil }
            let isMarked = chain.contains { $0.firstMatch(of: header) != nil }
            return isHeading && !isMarked
        }
    }
    /// A `Text(…)` or `TextField(…)` whose modifier chain pins a fixed `.frame(width:)` (WCAG 1.4.4).
    /// Non-text geometry frames (`Canvas`, `Slider`, `Form`, `Color`, `Circle`) sit outside these chains.
    static func fixedWidthTextControl(in text: String, pattern: Regex<AnyRegexOutput>) -> Bool {
        let chars = Array(text)
        let frame = try! Regex(#"^\.\s*frame\s*\("#)
        let width = try! Regex(#"(?:^|,)\s*width\s*:"#)
        return text.matches(of: pattern).contains { match in
            let chain = modifierChain(
                in: chars, after: text.distance(from: text.startIndex, to: match.range.upperBound) - 1)
            return chain.contains { modifier in
                guard let match = modifier.firstMatch(of: frame) else { return false }
                let arguments = Array(modifier[match.range.upperBound...])
                var i = 0, outer = ""
                while i < arguments.count && arguments[i] != ")" {
                    if "({[".contains(arguments[i]) {
                        i = balancedEnd(arguments, from: i)
                    } else {
                        outer.append(arguments[i])
                        i += 1
                    }
                }
                return outer.firstMatch(of: width) != nil
            }
        }
    }
    /// Reads the modifier chain following a call whose opening `(` sits at `callOpen`.
    static func modifierChain(in chars: [Character], after callOpen: Int) -> [String] {
        func skipSpace(_ index: inout Int) {
            while index < chars.count && chars[index].isWhitespace { index += 1 }
        }
        // A modifier can continue after any number of labeled trailing closures.
        func afterClosures(_ end: Int) -> Int {
            var start = end
            skipSpace(&start)
            guard start < chars.count && chars[start] == "{" else { return end }
            var index = balancedEnd(chars, from: start)
            while index < chars.count {
                var next = index
                skipSpace(&next)
                guard next < chars.count, chars[next].isLetter || chars[next] == "_" else { break }
                while next < chars.count && (chars[next].isLetter || chars[next].isNumber || chars[next] == "_") {
                    next += 1
                }
                skipSpace(&next)
                guard next < chars.count, chars[next] == ":" else { break }
                next += 1
                skipSpace(&next)
                guard next < chars.count, chars[next] == "{" else { break }
                index = balancedEnd(chars, from: next)
            }
            return index
        }
        var index = afterClosures(balancedEnd(chars, from: callOpen))
        var modifiers: [String] = []
        while true {
            var start = index
            skipSpace(&start)
            guard start < chars.count && chars[start] == "." else { break }
            index = start + 1
            skipSpace(&index)
            while index < chars.count && (chars[index].isLetter || chars[index].isNumber || chars[index] == "_") {
                index += 1
            }
            while true {
                var next = index
                skipSpace(&next)
                guard next < chars.count && chars[next] == "(" else { break }
                index = balancedEnd(chars, from: next)
            }
            index = afterClosures(index)
            modifiers.append(String(chars[start..<index]))
        }
        return modifiers
    }
    /// The index just past the bracketed group that opens at `start`, skipping string literals.
    static func balancedEnd(_ chars: [Character], from start: Int) -> Int {
        var index = start, stack: [Character] = [], quoted = false, escaped = false
        repeat {
            let ch = chars[index]
            if quoted {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    quoted = false
                }
            } else if ch == "\"" {
                quoted = true
            } else if ch == "(" {
                stack.append(")")
            } else if ch == "{" {
                stack.append("}")
            } else if ch == "[" {
                stack.append("]")
            } else if ch == stack.last {
                stack.removeLast()
            }
            index += 1
        } while index < chars.count && !stack.isEmpty
        return index
    }
    /// Label owns its icon's accessible name, including the trailing icon closure form.
    static func withoutLabelImages(_ text: String) -> String {
        var chars = Array(text)
        let pattern = try! Regex(#"\bLabel\s*(?=[({])"#)
        for match in text.matches(of: pattern).reversed() {
            var index = text.distance(from: text.startIndex, to: match.range.upperBound)
            let start = index
            while index < chars.count, chars[index] == "(" || chars[index] == "{" {
                var stack: [Character] = [], quoted = false, escaped = false
                repeat {
                    let ch = chars[index]
                    if quoted {
                        if escaped {
                            escaped = false
                        } else if ch == "\\" {
                            escaped = true
                        } else if ch == "\"" {
                            quoted = false
                        }
                    } else if ch == "\"" {
                        quoted = true
                    } else if ch == "(" {
                        stack.append(")")
                    } else if ch == "{" {
                        stack.append("}")
                    } else if ch == stack.last {
                        stack.removeLast()
                    }
                    index += 1
                } while index < chars.count && !stack.isEmpty
                while index < chars.count && chars[index].isWhitespace { index += 1 }
                if String(chars[index...]).hasPrefix("icon:") {
                    index += 5
                    while index < chars.count && chars[index].isWhitespace { index += 1 }
                }
            }
            let region = String(chars[start..<index]).replacingOccurrences(of: "Image", with: "_mage")
            chars.replaceSubrange(start..<index, with: region)
        }
        return String(chars)
    }
    static func withoutComments(_ text: String) -> String {
        let chars = Array(text);
        var output = "", index = 0, quoted = false, escaped = false, blockDepth = 0, lineComment = false
        while index < chars.count {
            let ch = chars[index], next = index + 1 < chars.count ? chars[index + 1] : "\0"
            if lineComment { if ch == "\n" { lineComment = false; output.append(ch) }; index += 1; continue }
            if blockDepth > 0 {
                if ch == "/" && next == "*" {
                    blockDepth += 1; index += 2
                } else if ch == "*" && next == "/" {
                    blockDepth -= 1; index += 2
                } else {
                    if ch == "\n" { output.append(ch) }; index += 1
                }
                continue
            }
            if !quoted && ch == "/" && next == "/" { lineComment = true; index += 2; continue }
            if !quoted && ch == "/" && next == "*" { blockDepth = 1; index += 2; continue }
            output.append(ch)
            if quoted {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    quoted = false
                }
            } else if ch == "\"" {
                quoted = true
            }
            index += 1
        }
        return output
    }
}
