import Foundation
import Testing

@testable import FPCore

struct ScriptGroupTests {
    @Test(arguments: [
        ("a", ScriptGroup.latin), ("1", .latin), (",", .latin), ("é", .latin), ("Ω", .greek), ("д", .cyrillic),
        ("ب", .arabic), ("א", .hebrew), ("न", .indic), ("ก", .southeastAsian), ("한", .hangul), ("あ", .kana),
        ("漢", .han), ("，", .cjkSymbols), ("、", .cjkSymbols), ("→", .symbols), ("☺", .symbols), ("€", .symbols),
        ("😀", .emoji), ("\u{1200}", .other),
    ])
    func groupOfMatchesReferenceCases(arguments: (String, ScriptGroup)) {
        #expect(ScriptGroup.of(arguments.0.unicodeScalars.first!) == arguments.1)
    }

    @Test func groupsAreOrderedAndLabelled() {
        #expect(ScriptGroup.allCases.count == 15)
        #expect(ScriptGroup.allCases.first == .latin)
        #expect(ScriptGroup.allCases.last == .other)
        #expect(ScriptGroup.allCases.reversed().sorted() == ScriptGroup.allCases)
        #expect(
            ScriptGroup.allCases.map(EnglishText.groupLabel) == [
                "Latin", "Greek", "Cyrillic", "Armenian & Georgian", "Hebrew", "Arabic", "Indic",
                "Thai, Lao, Khmer, Myanmar",
                "Hangul", "Kana", "Han", "CJK symbols & fullwidth", "Punctuation & symbols", "Emoji & pictographs",
                "Everything else",
            ])
    }

    @Test func groupsCoveredInGroupOrder() {
        #expect(ScriptGroup.groupsCovered(cps("漢a，")) == [.latin, .han, .cjkSymbols])
        #expect(ScriptGroup.groupsCovered(.empty).isEmpty)
    }

    @Test func complexGroupsMatchTheEngine() throws {
        struct Fixture: Decodable {
            struct Script: Decodable { let group: String }
            let complexGroups: [String]
            let scripts: [Script]
            private enum CodingKeys: String, CodingKey { case complexGroups = "complex_groups", scripts }
        }
        let fixture = try Fixtures.load(Fixture.self, "shaping/ot_alternatives.json")
        #expect(ScriptGroup.allCases.filter(\.needsShaping).map(\.rawValue) == fixture.complexGroups)
        #expect(fixture.scripts.allSatisfy { ScriptGroup(rawValue: $0.group) != nil })
    }

    @Test func codepointsPartitionTheTable() {
        let sets = ScriptGroup.allCases.map(ScriptGroup.codepoints)
        #expect(sets.reduce(0) { $0 + $1.count } == 0x110000)
        for left in sets.indices {
            for right in sets.indices where left < right { #expect(sets[left].intersection(sets[right]).isEmpty) }
        }
        #expect(ScriptGroup.counts(in: cps("ab漢，")) == [.latin: 2, .han: 1, .cjkSymbols: 1])
    }

    @Test func countsAndGroupsCoveredMatchPerGroupCodepoints() {
        func referenceCounts(in set: CodepointSet) -> [ScriptGroup: Int] {
            var expected: [ScriptGroup: Int] = [:]
            for group in ScriptGroup.allCases {
                let count = set.intersection(ScriptGroup.codepoints(of: group)).count
                if count > 0 { expected[group] = count }
            }
            return expected
        }
        func check(_ set: CodepointSet) {
            let expectedCounts = referenceCounts(in: set)
            let expectedGroups = ScriptGroup.allCases.filter { expectedCounts[$0] != nil }
            #expect(ScriptGroup.counts(in: set) == expectedCounts)
            #expect(ScriptGroup.groupsCovered(set) == expectedGroups)
        }

        let starts = ScriptGroupTable.starts
        var boundaryPoints: [UInt32] = [0x000000, 0x10FFFF]
        for start in starts {
            if start > 0 { boundaryPoints.append(start - 1) }
            boundaryPoints.append(start)
            if start < 0x10FFFF { boundaryPoints.append(start + 1) }
        }

        let boundarySets: [CodepointSet] = [
            .empty,
            CodepointSet(ranges: [0x000000...0x000000]),
            CodepointSet(ranges: [0x10FFFF...0x10FFFF]),
            CodepointSet(ranges: [0x000000...0x000000, 0x10FFFF...0x10FFFF]),
            CodepointSet(ranges: [0x000000...0x10FFFF]),
            // Multiple disjoint ranges inside the same table run (0x000000...0x0002B8 and 0x004E00...0x009FFF).
            CodepointSet(ranges: [0x000000...0x000010, 0x000020...0x000030, 0x0002B8...0x0002B8]),
            CodepointSet(ranges: [0x004E00...0x004E05, 0x004E10...0x004E20, 0x009FF0...0x009FFF]),
            // Ranges ending on exact run boundaries and crossing into subsequent runs.
            CodepointSet(ranges: [0x0002B8...0x0002B9, 0x00036F...0x000370, 0x033479...0x03347A]),
            CodepointSet(boundaryPoints),
        ]
        for set in boundarySets { check(set) }

        // Single-codepoint checks on selected run boundaries across the full table.
        for index in stride(from: 0, to: starts.count, by: 37) {
            let start = starts[index]
            check(CodepointSet(ranges: [start...start]))
            if start > 0 { check(CodepointSet(ranges: [(start - 1)...(start - 1)])) }
        }

        // Randomized sparse and fragmented sets across all Unicode planes.
        var seed: UInt64 = 0xD1CE_5C12_9876
        func nextUInt32() -> UInt32 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt32(truncatingIfNeeded: seed >> 32)
        }
        for _ in 0..<80 {
            let rangeCount = Int(nextUInt32() % 35)
            var ranges: [ClosedRange<UInt32>] = []
            ranges.reserveCapacity(rangeCount)
            for _ in 0..<rangeCount {
                let start = nextUInt32() % 0x110000
                let span = nextUInt32() % 2048
                let end = min(UInt32(0x10FFFF), start + span)
                ranges.append(start...end)
            }
            check(CodepointSet(ranges: ranges))
        }
    }
}
