// Colour by Font attribution tokens shared by the font cards and the preview (WCAG 1.4.1: never colour alone).
import AppKit
import SwiftUI

/// Distinct underline patterns paired with `MixPalette` colours so font attribution never relies on hue alone.
public enum MixUnderlinePattern: Int, CaseIterable, Equatable, Sendable {
    case single = 0
    case double = 1
    case dotted = 2
    case dashed = 3
    case dashDot = 4

    public var underlineStyle: NSUnderlineStyle {
        switch self {
        case .single: .single
        case .double: .double
        case .dotted: [.single, .patternDot]
        case .dashed: [.single, .patternDash]
        case .dashDot: [.single, .patternDashDot]
        }
    }

    public var localizedName: String {
        switch self {
        case .single:
            String(localized: "solid underline", bundle: .module, comment: "attribution.pattern.single")
        case .double:
            String(localized: "double underline", bundle: .module, comment: "attribution.pattern.double")
        case .dotted:
            String(localized: "dotted underline", bundle: .module, comment: "attribution.pattern.dotted")
        case .dashed:
            String(localized: "dashed underline", bundle: .module, comment: "attribution.pattern.dashed")
        case .dashDot:
            String(localized: "dash-dot underline", bundle: .module, comment: "attribution.pattern.dashDot")
        }
    }
}

/// Shared non-colour + colour attribution token linking a font card to its preview runs.
public struct MixAttributionToken: Equatable, Sendable {
    public let materialIndex: Int
    public var badgeNumber: Int { materialIndex + 1 }
    public let pattern: MixUnderlinePattern

    public init(materialIndex: Int) {
        let normalized = max(0, materialIndex)
        self.materialIndex = normalized
        let patterns = MixUnderlinePattern.allCases
        self.pattern = patterns[normalized % patterns.count]
    }

    public var underlineStyle: NSUnderlineStyle { pattern.underlineStyle }
    @MainActor public var colour: NSColor { MixPalette.colour(forMaterialAt: materialIndex) }
}

extension MixPalette {
    nonisolated public static func attributionToken(forMaterialAt index: Int) -> MixAttributionToken {
        MixAttributionToken(materialIndex: index)
    }
}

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
