import Foundation

public enum ScriptGroup: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable, Comparable {
    case latin, greek, cyrillic, armenianGeorgian = "armenian_georgian", hebrew, arabic, indic
    case southeastAsian = "southeast_asian", hangul, kana, han, cjkSymbols = "cjk_symbols", symbols, emoji, other

    private static let order = Dictionary(uniqueKeysWithValues: allCases.enumerated().map { ($1, $0) })
    private static let tableGroups = ScriptGroupTable.groups.map { allCases[Int($0)] }
    private static let coverage: [ScriptGroup: CodepointSet] = {
        var ranges: [ScriptGroup: [ClosedRange<UInt32>]] = [:]
        for index in ScriptGroupTable.starts.indices {
            let end = index + 1 < ScriptGroupTable.starts.count ? ScriptGroupTable.starts[index + 1] - 1 : 0x10FFFF
            ranges[tableGroups[index], default: []].append(ScriptGroupTable.starts[index]...end)
        }
        return ranges.mapValues { CodepointSet(ranges: $0) }
    }()

    public static func < (lhs: ScriptGroup, rhs: ScriptGroup) -> Bool { order[lhs]! < order[rhs]! }

    public static func of(_ cp: UInt32) -> ScriptGroup {
        guard cp <= 0x10FFFF else { return .other }
        var low = 0
        var high = ScriptGroupTable.starts.count
        while low < high {
            let middle = low + (high - low) / 2
            if ScriptGroupTable.starts[middle] <= cp { low = middle + 1 } else { high = middle }
        }
        return tableGroups[low - 1]
    }

    public static func of(_ scalar: Unicode.Scalar) -> ScriptGroup { of(scalar.value) }

    public static func groupsCovered(_ set: CodepointSet) -> [ScriptGroup] {
        guard !set.isEmpty else { return [] }
        let counts = rawCounts(in: set)
        var result: [ScriptGroup] = []
        for (index, group) in allCases.enumerated() where counts[index] > 0 {
            result.append(group)
        }
        return result
    }

    public static func codepoints(of group: ScriptGroup) -> CodepointSet { coverage[group] ?? .empty }

    public static func counts(in set: CodepointSet) -> [ScriptGroup: Int] {
        guard !set.isEmpty else { return [:] }
        let counts = rawCounts(in: set)
        var result: [ScriptGroup: Int] = [:]
        for (index, group) in allCases.enumerated() where counts[index] > 0 {
            result[group] = counts[index]
        }
        return result
    }

    private static func rawCounts(in set: CodepointSet) -> [Int] {
        var counts = Array(repeating: 0, count: allCases.count)
        guard !set.isEmpty else { return counts }
        let starts = ScriptGroupTable.starts
        let groups = ScriptGroupTable.groups
        let tableCount = starts.count
        var tableIndex = 0

        for range in set.ranges {
            let start = range.lowerBound
            let end = range.upperBound

            let currentRunEnd = tableIndex + 1 < tableCount ? starts[tableIndex + 1] - 1 : 0x10FFFF
            if currentRunEnd < start {
                var low = tableIndex + 1
                var high = tableCount
                while low < high {
                    let middle = low + (high - low) / 2
                    if starts[middle] <= start { low = middle + 1 } else { high = middle }
                }
                tableIndex = low - 1
            }

            var cursor = start
            while true {
                let runEnd = tableIndex + 1 < tableCount ? starts[tableIndex + 1] - 1 : 0x10FFFF
                let overlapEnd = min(end, runEnd)
                counts[Int(groups[tableIndex])] += Int(overlapEnd - cursor) + 1
                if overlapEnd == end { break }
                cursor = overlapEnd + 1
                tableIndex += 1
            }
        }
        return counts
    }

    // ENGINE-2: the engine determines per-face support within these complex groups.
    public var needsShaping: Bool {
        switch self {
        case .hebrew, .arabic, .indic, .southeastAsian: true
        default: false
        }
    }

    public var language: LanguageID? {
        switch self {
        case .latin: .latin
        case .greek: .greek
        case .cyrillic: .cyrillic
        case .armenianGeorgian: .armenianGeorgian
        case .hebrew: .hebrew
        case .arabic: .arabic
        case .indic: .indic
        case .southeastAsian: .southeastAsian
        case .hangul: .korean
        case .kana: .japanese
        case .han, .cjkSymbols: .chineseSimplified
        case .symbols, .emoji: .symbols
        case .other: nil
        }
    }
}
