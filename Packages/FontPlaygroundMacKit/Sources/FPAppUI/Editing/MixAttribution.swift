// Colour by Font attribution views shared by the font cards and the preview (WCAG 1.4.1: never colour alone).
// The tokens they draw (`MixAttributionToken`, `MixUnderlinePattern`) are in EditingShared.swift (ui-editing.md §S3).
import AppKit
import SwiftUI

/// Compact vector swatch depicting a `MixUnderlinePattern` beside a font badge.
@MainActor struct MixUnderlineSwatch: View {
    let pattern: MixUnderlinePattern
    let colour: Color

    var body: some View {
        Canvas { context, size in
            let midY = size.height / 2
            switch pattern {
            case .single:
                var path = Path()
                path.move(to: CGPoint(x: 0, y: midY))
                path.addLine(to: CGPoint(x: size.width, y: midY))
                context.stroke(path, with: .color(colour), lineWidth: 2)
            case .double:
                var top = Path()
                top.move(to: CGPoint(x: 0, y: midY - 2))
                top.addLine(to: CGPoint(x: size.width, y: midY - 2))
                var bottom = Path()
                bottom.move(to: CGPoint(x: 0, y: midY + 2))
                bottom.addLine(to: CGPoint(x: size.width, y: midY + 2))
                context.stroke(top, with: .color(colour), lineWidth: 1.5)
                context.stroke(bottom, with: .color(colour), lineWidth: 1.5)
            case .dotted:
                var path = Path()
                path.move(to: CGPoint(x: 1, y: midY))
                path.addLine(to: CGPoint(x: size.width - 1, y: midY))
                context.stroke(
                    path, with: .color(colour),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.5, 3.5]))
            case .dashed:
                var path = Path()
                path.move(to: CGPoint(x: 0, y: midY))
                path.addLine(to: CGPoint(x: size.width, y: midY))
                context.stroke(path, with: .color(colour), style: StrokeStyle(lineWidth: 2, dash: [4.5, 2.5]))
            case .dashDot:
                var path = Path()
                path.move(to: CGPoint(x: 0, y: midY))
                path.addLine(to: CGPoint(x: size.width, y: midY))
                context.stroke(path, with: .color(colour), style: StrokeStyle(lineWidth: 2, dash: [5, 2, 1.5, 2]))
            }
        }
        .frame(width: 18, height: 8)
        .accessibilityHidden(true)
    }
}

/// Shared numbered badge and matching underline swatch for font cards and the preview caret strip.
@MainActor struct MixAttributionBadge: View {
    let token: MixAttributionToken
    let showsColour: Bool
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        let colour = Color(nsColor: token.colour)
        HStack(spacing: 5) {
            Text(verbatim: token.badgeNumber.formatted(.number))
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(showsColour ? Color(nsColor: MixPalette.badgeForeground) : Color.secondary)
                .padding(.horizontal, 4)
                .frame(minWidth: 18, minHeight: 18)
                .background(Capsule().fill(showsColour ? colour : .clear))
                .overlay(
                    Capsule().stroke(
                        showsColour && !differentiateWithoutColor ? Color.clear : Color(nsColor: MixPalette.cardStroke),
                        lineWidth: 1))
            if showsColour {
                MixUnderlineSwatch(pattern: token.pattern, colour: colour)
            }
        }
        .fixedSize()
    }
}
