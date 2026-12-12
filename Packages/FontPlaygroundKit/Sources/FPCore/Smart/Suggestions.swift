import Foundation

public enum Suggestions {
    public static func suggestMaterials(
        missing: CodepointSet, candidates: [FaceRecord], main: FaceRecord?, limit: Int = 3,
        excluding: Set<FaceKey> = [], mainGlyphs: Int = 0, preferred: [PlatformPreferences.Entry] = []
    ) -> [FaceRecord] {
        guard !missing.isEmpty, limit > 0 else { return [] }
        let covered = candidates.enumerated().compactMap { order, face -> Candidate? in
            guard eligible(face, excluding: excluding) else { return nil }
            // ENGINE-2: mapped but unshapeable characters cannot improve the forged font.
            let count = missing.intersectionCount(face.plannableCoverage)
            return count > 0 ? Candidate(face: face, covered: count, order: order) : nil
        }
        let families = familyChoices(covered, near: main)
        let lookup = PlatformPreferences.RankLookup(preferred)
        return topFaces(from: families, limit: limit) { candidate in
            MaterialRankKey(
                exceedsBudget: GlyphBudget.exceedsGlyphBudget(candidate.face, mainGlyphs: mainGlyphs) ? 1 : 0,
                negativeCovered: -candidate.covered,
                preferenceRank: lookup.rank(of: candidate.face),
                glyphCount: candidate.face.glyphCount,
                order: candidate.order)
        }
    }

    private struct MaterialRankKey: Comparable {
        let exceedsBudget: Int
        let negativeCovered: Int
        let preferenceRank: Int
        let glyphCount: Int
        let order: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.exceedsBudget, lhs.negativeCovered, lhs.preferenceRank, lhs.glyphCount, lhs.order)
                < (rhs.exceedsBudget, rhs.negativeCovered, rhs.preferenceRank, rhs.glyphCount, rhs.order)
        }
    }

    static func topFaces<Key: Comparable>(
        from families: [Candidate], limit: Int, key: (Candidate) -> Key
    ) -> [FaceRecord] {
        guard limit > 0, !families.isEmpty else { return [] }
        if limit >= families.count || limit > 64 {
            let ranked = families.map { (key: key($0), face: $0.face) }
            return ranked.sorted { $0.key < $1.key }.prefix(limit).map(\.face)
        }
        var best: [(key: Key, face: FaceRecord)] = []
        best.reserveCapacity(limit)
        for candidate in families {
            let candidateKey = key(candidate)
            if best.count == limit, !(candidateKey < best[limit - 1].key) {
                continue
            }
            if best.count < limit {
                best.append((candidateKey, candidate.face))
            } else {
                best[limit - 1] = (candidateKey, candidate.face)
            }
            var index = best.count - 1
            while index > 0 && best[index].key < best[index - 1].key {
                best.swapAt(index, index - 1)
                index -= 1
            }
        }
        return best.map(\.face)
    }

    struct Candidate {
        var face: FaceRecord
        var covered: Int
        var order: Int
    }

    static func eligible(_ face: FaceRecord, excluding: Set<FaceKey>) -> Bool {
        // CATALOG-2: never suggest hidden or implausibly broad fallback faces such as LastResort.
        face.supported && !face.hidden && !face.suspiciousCoverage && !excluding.contains(face.key)
    }

    static func familyChoices(_ candidates: [Candidate], near main: FaceRecord?) -> [Candidate] {
        let wantItalic = main?.italic ?? false, wantWeight = main?.weightClass ?? Smart.defaultWeightClass
        var positions: [String: Int] = [:]
        var families: [Candidate] = []
        func rank(_ face: FaceRecord) -> (Int, Int) {
            (face.italic == wantItalic ? 0 : 1, abs(face.weightClass - wantWeight))
        }
        for candidate in candidates {
            if let index = positions[candidate.face.family] {
                if rank(candidate.face) < rank(families[index].face) {
                    // The family retains its first eligible catalog position even when another style wins.
                    families[index].face = candidate.face
                    families[index].covered = candidate.covered
                }
            } else {
                positions[candidate.face.family] = families.count
                families.append(candidate)
            }
        }
        return families
    }
}
