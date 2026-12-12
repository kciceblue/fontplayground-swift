import SwiftUI

public enum AccessibleIconTarget {
    /// Minimum pointer target size in points, meeting WCAG 2.2 SC 2.5.8 Target Size (Minimum).
    public static let minimumSize: CGFloat = 24
}

extension View {
    /// Expands an icon label to at least 24x24 pt with a rectangular hit region (WCAG 2.2 SC 2.5.8, Technique C42).
    func accessibleIconTarget() -> some View {
        frame(minWidth: AccessibleIconTarget.minimumSize, minHeight: AccessibleIconTarget.minimumSize)
            .contentShape(Rectangle())
    }
}

@MainActor public struct IconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    public init(symbol: String, label: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }
    public var body: some View {
        Button(action: action) {
            Image(systemName: symbol).accessibleIconTarget()
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(label))
        .help(Text(label))
    }
}

@MainActor public struct IconMenu<Content: View>: View {
    let symbol: String
    let label: String
    let content: Content
    public init(symbol: String, label: String, @ViewBuilder content: () -> Content) {
        self.symbol = symbol
        self.label = label
        self.content = content()
    }
    public var body: some View {
        // `.borderless` would back this with an NSPopUpButton that draws the label as a 15 pt image and ignores its
        // frame (21x15 pt click area). `.plain` keeps the label in SwiftUI, so its frame and content shape take clicks.
        Menu {
            content
        } label: {
            Image(systemName: symbol).accessibleIconTarget()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(Text(label))
        .help(Text(label))
    }
}

public struct DecorativeSymbol: View {
    let symbol: String
    public init(_ symbol: String) { self.symbol = symbol }
    public var body: some View { Image(systemName: symbol).accessibilityHidden(true) }
}
