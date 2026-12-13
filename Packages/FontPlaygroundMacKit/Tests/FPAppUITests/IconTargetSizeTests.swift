import AppKit
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor struct IconTargetSizeTests {
    @Test func accessibleIconTargetMeetsWCAGMinimum() {
        #expect(AccessibleIconTarget.minimumSize >= 24)
    }

    @Test func iconButtonMeetsMinimumTargetSize() throws {
        let cases: [(symbol: String, label: String)] = [
            ("plus", ShellText.addFontFolderAccessibilityLabel),
            ("minus", ShellText.removeFolderAccessibilityLabel),
            ("xmark", ShellText.dismiss),
        ]
        for item in cases {
            try Self.expectFullTarget(IconButton(symbol: item.symbol, label: item.label) {}, name: item.symbol)
        }
    }

    @Test(arguments: [false, true])
    func circularInspectorFocusKeepsTheFullClickTarget(isPresented: Bool) throws {
        try Self.expectFullTarget(InspectorToolbarButton(isPresented: isPresented) {}, name: "sidebar.trailing")
    }

    @Test func iconMenuMeetsMinimumTargetSize() throws {
        let label = RecipeText.moreActionsAccessibilityLabel(family: "Helvetica")
        try Self.expectFullTarget(
            IconMenu(symbol: "ellipsis.circle", label: label) {
                Button(RecipeText.remove, role: .destructive) {}
            }, name: "ellipsis.circle")
    }

    /// Layout size alone does not prove the click area. A `.borderless` menu is an NSPopUpButton that ignores its
    /// label's frame (21x15 pt), and a frame outside a `Button` leaves AppKit clicks on a glyph-sized NSButton. So the
    /// control is also hosted off-screen in a 24x24 pt window, and every point of that square must reach the view that
    /// receives a click on the glyph. SwiftUI-drawn controls then resolve the click through the label's content shape.
    static func expectFullTarget<V: View>(_ view: V, name: String) throws {
        let side = AccessibleIconTarget.minimumSize
        let size = NSHostingController(rootView: view).sizeThatFits(in: .zero)
        #expect(size.width >= side, "\(name) width=\(size.width)")
        #expect(size.height >= side, "\(name) height=\(size.height)")
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: side, height: side)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let frameView = try #require(host.superview)
        func receiver(_ x: CGFloat, _ y: CGFloat) -> NSView? {
            host.hitTest(host.convert(NSPoint(x: x, y: y), to: frameView))
        }
        let glyph = try #require(receiver(side / 2, side / 2))
        var misses = 0, firstMiss = ""
        for x in stride(from: 0.5, to: side, by: 1) {
            for y in stride(from: 0.5, to: side, by: 1) where receiver(x, y) !== glyph {
                if misses == 0 { firstMiss = "(\(x), \(y)) → \(receiver(x, y).map { "\(type(of: $0))" } ?? "nil")" }
                misses += 1
            }
        }
        #expect(misses == 0, "\(name): glyph clicks reach \(type(of: glyph)); \(misses) points miss, e.g. \(firstMiss)")
        #expect(!window.isVisible)
    }
}
