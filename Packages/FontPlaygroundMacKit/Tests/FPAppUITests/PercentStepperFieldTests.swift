import AppKit
import Foundation
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor @Observable final class LockableSize {
    var percent = 100
    var isLocked = false
}

/// The same wiring as the recipe card and the Advanced inspector: the model refuses edits while a build runs, and
/// the field is disabled for that time.
private struct LockableSizeField: View {
    let size: LockableSize
    var body: some View {
        PercentStepperField(
            title: RecipeText.size, value: size.percent, accessibilityLabel: RecipeText.size,
            formattedValue: AdvancedText.percent(size.percent),
            onCommit: { percent in if !size.isLocked { size.percent = percent } }
        ).disabled(size.isLocked)
    }
}

@MainActor struct PercentStepperFieldTests {
    @Test func acceptedEditCommitsTheClampedSize() throws {
        let size = LockableSize()
        let (window, host) = Self.host(size); defer { window.close() }
        try type("250", in: window, host: host, submit: true)
        #expect(size.percent == 250 && Self.textField(in: host)?.stringValue == "250")
        try type("5000", in: window, host: host, submit: true)
        #expect(size.percent == 1000 && Self.textField(in: host)?.stringValue == 1000.formatted(.number))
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
    static func textField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for subview in view.subviews { if let field = textField(in: subview) { return field } }
        return nil
    }
}
