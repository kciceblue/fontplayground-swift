import Foundation
import Testing

@testable import FPCore

struct CodepointSetTests {
    @Test func normalisesUnsortedOverlappingInput() {
        let coverage = CodepointSet(ranges: [5...9, 1...3, 4...4, 20...20])
        #expect(coverage.ranges == [1...9, 20...20])
        #expect(coverage.count == 10)
        #expect(CodepointSet([UInt32(2), 2, 1]).codepoints == [1, 2])
        #expect(CodepointSet.empty.isEmpty && CodepointSet.empty.count == 0)
    }

    @Test func containsUsesBinarySearch() {
        let coverage = CodepointSet(ranges: [1...9, 20...20, 0x10FFFD...0x10FFFF])
        for value: UInt32 in [1, 5, 9, 20, 0x10FFFD, 0x10FFFF] { #expect(coverage.contains(value)) }
        for value: UInt32 in [0, 10, 19, 21, 0x10FFFC, 0x110000, UInt32.max] { #expect(!coverage.contains(value)) }
        #expect(!CodepointSet.empty.contains(UInt32(0)))
        #expect(CodepointSet(scalarsOf: "漢").contains("漢".unicodeScalars.first!))
    }

    @Test func setAlgebraMatchesNaiveSets() {
        var seed: UInt64 = 0xCAFE_F00D
        func next() -> UInt32 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return UInt32(seed >> 32) % 300
        }
        for _ in 0..<200 {
            let a = CodepointSet((0..<Int(next() % 70)).map { _ in next() })
            let b = CodepointSet((0..<Int(next() % 70)).map { _ in next() })
            let left = Set(a.codepoints)
            let right = Set(b.codepoints)
            #expect(Set(a.intersection(b).codepoints) == left.intersection(right))
            #expect(a.intersectionCount(b) == left.intersection(right).count)
            #expect(Set(a.union(b).codepoints) == left.union(right))
            #expect(Set(a.subtracting(b).codepoints) == left.subtracting(right))
            #expect(a.isSuperset(of: b) == left.isSuperset(of: right))
        }
        let all = CodepointSet(ranges: [0...0x10FFFF])
        let ends = CodepointSet(ranges: [0...0, 0x10FFFF...0x10FFFF])
        #expect(all.subtracting(ends).ranges == [1...0x10FFFE])
        #expect(all.subtracting(all).isEmpty)
        #expect(
            CodepointSet(ranges: [1...3, 5...8]).subtracting(CodepointSet(ranges: [2...6])).ranges == [1...1, 7...8])
    }

    @Test(arguments: ["[[3,1]]", "[[0,1114112]]", "[[1]]", "[[1,2,3]]", "[[-1,2]]", "[[1.5,2]]", "[[\"a\",2]]"])
    func rejectsInvalidJSONRanges(_ json: String) {
        do {
            _ = try JSONDecoder().decode(CodepointSet.self, from: Data(json.utf8))
            Issue.record("Invalid coverage decoded: \(json)")
        } catch DecodingError.dataCorrupted {
            // The range wire format rejects malformed entries as data corruption.
        } catch {
            Issue.record("Wrong decoding error: \(error)")
        }
    }

    @Test func jsonRoundTrip() throws {
        let value = CodepointSet(ranges: [2...4, 0xD800...0xDFFF, 0x10FFFF...0x10FFFF])
        let bytes = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(CodepointSet.self, from: bytes) == value)
        #expect(try JSONDecoder().decode(CodepointSet.self, from: Data("[[5,9],[1,4]]".utf8)).ranges == [1...9])
    }

    @Test func sortedFastPathAndFallbackNormalization() throws {
        // Empty and already-normalized (strictly sorted, non-overlapping, non-adjacent) inputs.
        #expect(CodepointSet(ranges: []).isEmpty && CodepointSet(ranges: []).count == 0)
        let single = CodepointSet(ranges: [65...90])
        #expect(single.ranges == [65...90] && single.count == 26)
        let normalizedRanges: [ClosedRange<UInt32>] = [0...10, 12...20, 0x4E00...0x4E10, 0x10FFFF...0x10FFFF]
        let normalized = CodepointSet(ranges: normalizedRanges)
        #expect(normalized.ranges == normalizedRanges)
        #expect(normalized.count == 11 + 9 + 17 + 1)

        // Streamed JSON fast path matches init(ranges:).
        let emptyDecoded = try JSONDecoder().decode(CodepointSet.self, from: Data("[]".utf8))
        #expect(emptyDecoded.isEmpty && emptyDecoded.count == 0)
        let normalizedJSON = "[[0,10],[12,20],[19968,19984],[1114111,1114111]]"
        let fastDecoded = try JSONDecoder().decode(CodepointSet.self, from: Data(normalizedJSON.utf8))
        #expect(fastDecoded == normalized && fastDecoded.count == normalized.count)

        // Adjacent, overlapping, duplicate, and unsorted inputs trigger fallback sort-and-merge.
        let cases: [(json: String, ranges: [ClosedRange<UInt32>], expected: [ClosedRange<UInt32>], count: Int)] = [
            ("[[1,3],[4,6]]", [1...3, 4...6], [1...6], 6),
            ("[[1,5],[3,7]]", [1...5, 3...7], [1...7], 7),
            ("[[5,9],[5,9]]", [5...9, 5...9], [5...9], 5),
            (
                "[[10,12],[1,2],[3,4],[20,25],[15,22]]", [10...12, 1...2, 3...4, 20...25, 15...22],
                [1...4, 10...12, 15...25], 18
            ),
        ]
        for entry in cases {
            let fromRanges = CodepointSet(ranges: entry.ranges)
            let fromJSON = try JSONDecoder().decode(CodepointSet.self, from: Data(entry.json.utf8))
            #expect(fromRanges.ranges == entry.expected && fromRanges.count == entry.count)
            #expect(fromJSON == fromRanges && fromJSON.count == entry.count)
        }
    }

    @Test(arguments: ["[[]]", "{}", "123", "[1,2]", "[[1,null]]", "[[4294967296,4294967297]]"])
    func rejectsAdditionalMalformedJSON(_ json: String) {
        do {
            _ = try JSONDecoder().decode(CodepointSet.self, from: Data(json.utf8))
            Issue.record("Invalid coverage decoded: \(json)")
        } catch DecodingError.dataCorrupted {
            // Streamed pair decoding rejects structural, count, and type errors as data corruption.
        } catch {
            Issue.record("Wrong decoding error: \(error)")
        }
    }

    @Test func emptySetFastPaths() {
        let coverage = CodepointSet(ranges: [0x0041...0x005A, 0x4E00...0x4E0F])
        #expect(coverage.subtracting(.empty) == coverage)
        #expect(coverage.subtracting(.empty).count == coverage.count)
        #expect(CodepointSet.empty.subtracting(coverage).isEmpty)
        #expect(CodepointSet.empty.subtracting(.empty).isEmpty)
        #expect(coverage.intersection(.empty).isEmpty)
        #expect(CodepointSet.empty.intersection(coverage).isEmpty)
        #expect(CodepointSet.empty.intersection(.empty).isEmpty)
        #expect(coverage.intersectionCount(.empty) == 0)
        #expect(CodepointSet.empty.intersectionCount(coverage) == 0)
        #expect(CodepointSet.empty.intersectionCount(.empty) == 0)
    }

    @Test func intersectionCountMatchesIntersectionAcrossEdgeAndRandomSets() {
        let fullUnicode = CodepointSet(ranges: [0...0x10FFFF])
        let fixedSets: [CodepointSet] = [
            .empty,
            CodepointSet(ranges: [0...0]),
            CodepointSet(ranges: [0x10FFFF...0x10FFFF]),
            CodepointSet(ranges: [0...0, 0x10FFFF...0x10FFFF]),
            CodepointSet(ranges: [0...10, 20...30, 40...40]),
            CodepointSet(ranges: [11...19, 31...39, 41...50]),
            CodepointSet(ranges: [5...25, 30...40, 0x10FFFE...0x10FFFF]),
            CodepointSet(ranges: [0...10, 15...25, 30...40]),
            fullUnicode,
        ]
        for left in fixedSets {
            for right in fixedSets {
                #expect(left.intersectionCount(right) == left.intersection(right).count)
            }
        }
        #expect(fullUnicode.intersectionCount(fullUnicode) == 0x110000)

        var seed: UInt64 = 0x5EED_C0DE_1234
        func nextUInt32() -> UInt32 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt32(truncatingIfNeeded: seed >> 32)
        }
        func randomUnicodeSet(rangeCount: Int) -> CodepointSet {
            var ranges: [ClosedRange<UInt32>] = []
            ranges.reserveCapacity(rangeCount)
            for _ in 0..<rangeCount {
                let start = nextUInt32() % 0x110000
                let span = nextUInt32() % 4096
                let end = min(UInt32(0x10FFFF), start + span)
                ranges.append(start...end)
            }
            return CodepointSet(ranges: ranges)
        }

        for _ in 0..<100 {
            let a = randomUnicodeSet(rangeCount: Int(nextUInt32() % 40))
            let b = randomUnicodeSet(rangeCount: Int(nextUInt32() % 40))
            #expect(a.intersectionCount(b) == a.intersection(b).count)
            #expect(b.intersectionCount(a) == a.intersectionCount(b))
        }
    }
}
