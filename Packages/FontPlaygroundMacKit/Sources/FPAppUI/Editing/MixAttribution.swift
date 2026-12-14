// Colour by Font attribution views shared by the font cards and the preview (WCAG 1.4.1: never colour alone).
// The tokens they draw (`MixAttributionToken`, `MixUnderlinePattern`) are in EditingShared.swift (ui-editing.md §S3).
import AppKit
import SwiftUI

/// Compact vector swatch depicting a `MixUnderlinePattern` beside a font badge.
@MainActor struct MixUnderlineSwatch: View {
    let pattern: MixUnderlinePattern
    let colour: Color
    @Environment(\.editingTextScale) private var scale
    @ScaledMetric(relativeTo: .caption2) private var width: CGFloat = 18
    @ScaledMetric(relativeTo: .caption2) private var height: CGFloat = 8

    var body: some View {
        Canvas { context, size in
            let midY = size.height / 2
            let strokeWidth = 2 * scale
            switch pattern {
            case .single:
                var path = Path()
                path.move(to: CGPoint(x: 0, y: midY))
                path.addLine(to: CGPoint(x: size.width, y: midY))
                context.stroke(path, with: .color(colour), lineWidth: strokeWidth)
            case .double:
                let offset = 2 * scale
                var top = Path()
                top.move(to: CGPoint(x: 0, y: midY - offset))
                top.addLine(to: CGPoint(x: size.width, y: midY - offset))
                var bottom = Path()
                bottom.move(to: CGPoint(x: 0, y: midY + offset))
                bottom.addLine(to: CGPoint(x: size.width, y: midY + offset))
                let lineWidth = 1.5 * scale
                context.stroke(top, with: .color(colour), lineWidth: lineWidth)
                context.stroke(bottom, with: .color(colour), lineWidth: lineWidth)
            case .dotted:
                let inset = 1 * scale
                var path = Path()
                path.move(to: CGPoint(x: inset, y: midY))
                path.addLine(to: CGPoint(x: size.width - inset, y: midY))
                context.stroke(
                    path, with: .color(colour),
                    style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, dash: [0.5 * scale, 3.5 * scale]))
            case .dashed:
                var path = Path()
                path.move(to: CGPoint(x: 0, y: midY))
                path.addLine(to: CGPoint(x: size.width, y: midY))
                context.stroke(
                    path, with: .color(colour),
                    style: StrokeStyle(lineWidth: strokeWidth, dash: [4.5 * scale, 2.5 * scale]))
            case .dashDot:
                var path = Path()
                path.move(to: CGPoint(x: 0, y: midY))
                path.addLine(to: CGPoint(x: size.width, y: midY))
                context.stroke(
                    path, with: .color(colour),
                    style: StrokeStyle(
                        lineWidth: strokeWidth, dash: [5 * scale, 2 * scale, 1.5 * scale, 2 * scale]))
            }
        }
        .frame(width: width * scale, height: height * scale)
        .accessibilityHidden(true)
    }
}

/// Shared numbered badge and matching underline swatch for font cards and the preview caret strip.
@MainActor struct MixAttributionBadge: View {
    let token: MixAttributionToken
    let showsColour: Bool
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.editingTextScale) private var scale
    @ScaledMetric(relativeTo: .caption2) private var fontSize: CGFloat = 10
    @ScaledMetric(relativeTo: .caption2) private var minSize: CGFloat = 18
    @ScaledMetric(relativeTo: .caption2) private var horizontalPadding: CGFloat = 4
    @ScaledMetric(relativeTo: .caption2) private var spacing: CGFloat = 5

    var body: some View {
        let colour = Color(nsColor: token.colour)
        HStack(spacing: spacing * scale) {
            Text(verbatim: token.badgeNumber.formatted(.number))
                .font(.scaledSystem(size: fontSize * scale, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(showsColour ? Color(nsColor: MixPalette.badgeForeground) : Color.secondary)
                .padding(.horizontal, horizontalPadding * scale)
                .frame(minWidth: minSize * scale, minHeight: minSize * scale)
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
