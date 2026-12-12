import SwiftUI

public extension Font {
    /// Creates a system font from a point size that has already been scaled with `@ScaledMetric`.
    /// Prefer semantic text styles (`.body`, `.headline`, `.caption`) whenever a numeric point size is unnecessary.
    static func scaledSystem(size: CGFloat, weight: Weight = .regular, design: Design = .default) -> Font {
        .system(size: size, weight: weight, design: design)
    }
}
