import AppKit
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor struct IconTargetSizeTests {
    @Test func accessibleIconTargetMeetsWCAGMinimum() {
        #expect(AccessibleIconTarget.minimumSize >= 24)
    }

    @Test func iconButtonMeetsMinimumTargetSize() {
        let cases: [(symbol: String, label: String)] = [
            ("plus", ShellText.addFontFolderAccessibilityLabel),
            ("minus", ShellText.removeFolderAccessibilityLabel),
            ("xmark", ShellText.dismiss),
            ("sidebar.trailing", ShellText.showAdvanced),
        ]
        for item in cases {
            let size = NSHostingController(rootView: IconButton(symbol: item.symbol, label: item.label) {})
                .sizeThatFits(in: .zero)
            #expect(size.width >= AccessibleIconTarget.minimumSize, "\(item.symbol) width=\(size.width)")
            #expect(size.height >= AccessibleIconTarget.minimumSize, "\(item.symbol) height=\(size.height)")
        }
    }

    @Test func iconMenuMeetsMinimumTargetSize() {
        let label = RecipeText.moreActionsAccessibilityLabel(family: "Helvetica")
        let size = NSHostingController(
            rootView: IconMenu(symbol: "ellipsis.circle", label: label) {
                Button(RecipeText.remove, role: .destructive) {}
            }
        ).sizeThatFits(in: .zero)
        #expect(size.width >= AccessibleIconTarget.minimumSize, "ellipsis.circle width=\(size.width)")
        #expect(size.height >= AccessibleIconTarget.minimumSize, "ellipsis.circle height=\(size.height)")
    }
}
