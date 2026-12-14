import FPCore
import Foundation

public enum PreviewMode: Equatable {
    case empty
    case mix(Mix)
    case trial(PreviewTrial)
    case built(BuiltFontPreview, coverage: CharacterSet)

    public func hasSameRouting(as other: PreviewMode) -> Bool {
        switch (self, other) {
        case (.empty, .empty):
            true
        case (.mix(let lhs), .mix(let rhs)):
            lhs.hasSameRouting(as: rhs)
        case (.trial(let lhs), .trial(let rhs)):
            lhs.mix.hasSameRouting(as: rhs.mix)
        case (.built(let lhsBuilt, let lhsCoverage), .built(let rhsBuilt, let rhsCoverage)):
            lhsBuilt == rhsBuilt && lhsCoverage == rhsCoverage
        default:
            false
        }
    }
}
public struct PreviewConfiguration: Equatable {
    public var mode: PreviewMode
    public var pointSize: Int
    public var colourByFont: Bool
    // Reapply a replaced output even when its URL, coverage and routing are unchanged.
    var builtFileRevision = 0
    public init(mode: PreviewMode, pointSize: Int, colourByFont: Bool) {
        self.mode = mode; self.pointSize = pointSize; self.colourByFont = colourByFont
    }
    public static func make(
        recipe: Recipe, mix: Mix? = nil, forgeSpec: ForgeSpec? = nil, trial: PreviewTrial?, built: BuiltFontPreview?,
        builtCoverage: CharacterSet?, pointSize: Int, colourByFont: Bool
    ) -> PreviewConfiguration {
        let mode: PreviewMode
        if let trial {
            mode = .trial(trial)
        } else if let built, let coverage = builtCoverage, built.spec == (forgeSpec ?? recipe.forgeSpec()) {
            mode = .built(built, coverage: coverage)
        } else if recipe.materials.isEmpty {
            mode = .empty
        } else {
            mode = .mix(mix ?? recipe.mix())
        }
        return .init(mode: mode, pointSize: pointSize, colourByFont: colourByFont)
    }
    public func source(of scalar: Unicode.Scalar) -> Int? {
        switch mode {
        case .empty: 0
        case .mix(let mix): mix.source(of: scalar)
        case .trial(let trial): trial.mix.source(of: scalar)
        case .built(_, let coverage): coverage.contains(scalar) ? 0 : nil
        }
    }
    @TaskLocal static var missingScalarsObserver: (@Sendable () -> Void)?

    public func missingScalars(in text: String) -> [Unicode.Scalar] {
        Self.missingScalarsObserver?()
        if case .empty = mode { return [] }
        return TextUtil.visibleScalars(in: text).filter { source(of: $0) == nil }
    }
    var mix: Mix? {
        switch mode {
        case .mix(let mix): mix;
        case .trial(let trial): trial.mix;
        default: nil
        }
    }
    var isBuilt: Bool { if case .built = mode { true } else { false } }
}
