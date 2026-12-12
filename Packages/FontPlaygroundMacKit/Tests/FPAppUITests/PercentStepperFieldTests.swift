import AppKit
import Foundation
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor @Observable final class LockableSize {
    var percent = 100
    var isLocked = false
    var announcements: [String] = []
}

/// The same wiring as the recipe card and the Advanced inspector: the model refuses edits while a build runs, and
/// the field is disabled for that time.
private struct LockableSizeField: View {
    let size: LockableSize
    var body: some View {
        PercentStepperField(
            title: RecipeText.size, value: size.percent, accessibilityLabel: RecipeText.size,
            announce: { size.announcements.append($0) },
            onCommit: { percent in if !size.isLocked { size.percent = percent } }
        ).disabled(size.isLocked)
    }
}

@MainActor struct PercentStepperFieldTests {
    @Test func acceptedEditCommitsAndOutOfRangeEditIsRejectedNotClamped() throws {
        let size = LockableSize()
        let (window, host) = Self.host(size); defer { window.close() }
        try type("250", in: window, host: host, submit: true)
        #expect(size.percent == 250 && Self.textField(in: host)?.stringValue == "250")
        #expect(size.announcements.isEmpty)
        // Out of range: the model keeps 250, the typed text stays, and the error is announced once.
        try type("5000", in: window, host: host, submit: true)
        #expect(size.percent == 250 && Self.textField(in: host)?.stringValue == "5000")
        #expect(size.announcements == [SizePercentText.aboveMaximumError])
        try type("abc", in: window, host: host, submit: true)
        #expect(size.percent == 250 && Self.textField(in: host)?.stringValue == "abc")
        #expect(size.announcements == [SizePercentText.aboveMaximumError, SizePercentText.nonNumericError])
        // A valid number commits and shows as the plain committed number.
        try type("+300", in: window, host: host, submit: true)
        #expect(size.percent == 300 && Self.textField(in: host)?.stringValue == "300")
        #expect(size.announcements.count == 2)
    }
    @Test func escapeRestoresTheCommittedSize() throws {
        let size = LockableSize()
        let (window, host) = Self.host(size); defer { window.close() }
        try type("5000", in: window, host: host, submit: true)
        #expect(size.percent == 100 && Self.textField(in: host)?.stringValue == "5000")
        let editor = try #require(Self.textField(in: host)?.currentEditor() as? NSTextView)
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        Self.settle(host)
        #expect(size.percent == 100 && Self.textField(in: host)?.stringValue == "100")
    }
    @Test func modelChangeReplacesARejectedDraft() throws {
        let size = LockableSize()
        let (window, host) = Self.host(size); defer { window.close() }
        try type("9", in: window, host: host, submit: true)
        #expect(size.percent == 100 && Self.textField(in: host)?.stringValue == "9")
        #expect(size.announcements == [SizePercentText.belowMinimumError])
        size.percent = 120
        Self.settle(host)
        #expect(Self.textField(in: host)?.stringValue == "120")
    }
    @Test func refusedEditShowsTheKeptSize() throws {
        let size = LockableSize()
        let (window, host) = Self.host(size); defer { window.close() }
        #expect(Self.textField(in: host)?.stringValue == "100")
        // Type 150 without committing it, then a build locks the recipe: losing focus commits the draft, which the
        // model refuses.
        try type("150", in: window, host: host, submit: false)
        size.isLocked = true
        Self.settle(host)
        #expect(size.percent == 100)
        #expect(Self.textField(in: host)?.stringValue == "100")
        size.isLocked = false
        Self.settle(host)
        #expect(size.percent == 100)
        #expect(Self.textField(in: host)?.stringValue == "100")
    }
    @Test func buildDropsARejectedDraftAndItsError() throws {
        // SwiftUI draws the caption and the error itself (no AppKit views, and no accessibility tree in a window that
        // is never shown), so the test looks at what is drawn: the error is the only red, and a field that has
        // dropped its draft must draw exactly like one that never had a draft.
        let size = LockableSize()
        let (window, host) = Self.host(size); defer { window.close() }
        let kept = LockableSize()
        let (keptWindow, keptHost) = Self.host(kept); defer { keptWindow.close() }
        #expect(try Self.errorPixelCount(host) == 0)
        // Out of range: the model keeps 100, the typed text stays, and the error is announced and replaces the
        // caption. Focus leaves the field, so no selection is drawn; that commit repeats the error without a word.
        try type("5000", in: window, host: host, submit: true)
        #expect(window.makeFirstResponder(nil))
        Self.settle(host)
        #expect(size.percent == 100 && Self.textField(in: host)?.stringValue == "5000")
        #expect(size.announcements == [SizePercentText.aboveMaximumError])
        #expect(try Self.errorPixelCount(host) > 0, "the inline error shows")
        // A build disables the field: the rejected draft and its error go, and the kept size shows with its caption.
        size.isLocked = true
        kept.isLocked = true
        Self.settle(host)
        #expect(size.percent == 100 && Self.textField(in: host)?.stringValue == "100")
        #expect(try Self.errorPixelCount(host) == 0, "the error is gone")
        #expect(try Self.pixels(host) == Self.pixels(keptHost), "the kept size and the caption")
        // Enabled again, it still draws as the kept size, and nothing more was announced.
        size.isLocked = false
        kept.isLocked = false
        Self.settle(host)
        #expect(size.percent == 100 && Self.textField(in: host)?.stringValue == "100")
        #expect(try Self.pixels(host) == Self.pixels(keptHost), "the kept size and the caption")
        #expect(size.announcements == [SizePercentText.aboveMaximumError])
    }
    @Test func rendersWithinNarrowInspectorWidth() {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        // The production row: no fixed frame, so the fitting width is what its label and controls need. The
        // inspector's minimum is 260 pt and the grouped form takes about 40 pt of insets.
        let host = NSHostingView(
            rootView: LabeledContent(AdvancedText.defaultSize) {
                PercentStepperField(
                    title: AdvancedText.defaultSize,
                    value: 100,
                    step: 1,
                    accessibilityLabel: AdvancedText.defaultSizeAccessibilityLabel,
                    alignment: .trailing,
                    announce: { _ in },
                    onCommit: { _ in }
                )
            }.help(AdvancedText.defaultSizeHelp)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 80), styleMask: [.borderless], backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width > 0 && host.fittingSize.width <= 220, "\(host.fittingSize)")
        #expect(!window.isVisible)
    }
    static func host(_ size: LockableSize) -> (NSWindow, NSView) {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: LockableSizeField(size: size))
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 40)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = host
        settle(host)
        return (window, host)
    }
    private func type(_ text: String, in window: NSWindow, host: NSView, submit: Bool) throws {
        let field = try #require(Self.textField(in: host))
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        if submit { editor.insertNewline(nil) }
        Self.settle(host)
    }
    static func settle(_ host: NSView) {
        for _ in 0..<5 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
        }
    }
    static func bitmap(_ host: NSView) throws -> NSBitmapImageRep {
        settle(host)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }
    static func pixels(_ host: NSView) throws -> Data {
        let bitmap = try bitmap(host)
        let bytes = try #require(bitmap.bitmapData)
        return Data(bytes: bytes, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }
    /// Clearly red pixels: only the inline error (`MixPalette.errorText`, red in light and dark) draws any. The field
    /// text, the caption and the stepper are greys, and no focus ring or caret is drawn in a window that isn't key.
    static func errorPixelCount(_ host: NSView) throws -> Int {
        let bitmap = try bitmap(host)
        var count = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let colour = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), colour.alphaComponent > 0.3
                else { continue }
                let (r, g, b) = (colour.redComponent, colour.greenComponent, colour.blueComponent)
                if r - max(g, b) > 0.25 * colour.alphaComponent { count += 1 }
            }
        }
        return count
    }
    static func textField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for subview in view.subviews { if let field = textField(in: subview) { return field } }
        return nil
    }
}
