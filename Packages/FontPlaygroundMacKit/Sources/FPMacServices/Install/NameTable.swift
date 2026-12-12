import CoreText
import Foundation

public enum NameTableError: Error, Equatable { case malformed }
public struct NameRecord: Hashable, Sendable {
    public var platformID, encodingID, languageID, nameID: UInt16
    public var value: String
}
public struct NameTable: Sendable {
    public let records: [NameRecord]
    public init(data: Data) throws {
        var records: [NameRecord] = []
        try Self.forEachRecord(in: data, matching: { _ in true }) { records.append($0) }
        self.records = records
    }
    init(data: Data, nameIDs: Set<UInt16>) throws {
        var records: [NameRecord] = []
        try Self.forEachRecord(in: data, matching: { nameIDs.contains($0) }) { records.append($0) }
        self.records = records
    }
    static func conflictNameKeys(in data: Data, fold: (String) -> String) throws -> (
        families: Set<String>, fullNames: Set<String>
    ) {
        var families: Set<String> = []
        var fullNames: Set<String> = []
        try forEachRecord(in: data, requireComplete: true, matching: { $0 == 1 || $0 == 4 || $0 == 16 || $0 == 21 }) {
            record in
            let folded = fold(record.value)
            guard !folded.isEmpty else { return }
            if record.nameID == 4 {
                fullNames.insert(folded)
            } else {
                families.insert(folded)
            }
        }
        return (families, fullNames)
    }
    private static func forEachRecord(
        in data: Data, requireComplete: Bool = false, matching includeNameID: (UInt16) -> Bool,
        body: (NameRecord) -> Void
    ) throws {
        try data.withUnsafeBytes { raw in
            let count = raw.count
            func word(_ offset: Int) -> Int { Int(raw[offset]) << 8 | Int(raw[offset + 1]) }
            guard count >= 6, word(0) <= 1, word(4) <= count else { throw NameTableError.malformed }
            let recordCount = word(2)
            let base = word(4)
            // The public reader salvages individual records. The conflict index must never
            // interpret string storage as more records or cache a truncated record array.
            if requireComplete && 6 + recordCount * 12 > base { throw NameTableError.malformed }
            let dataStart = data.startIndex
            for index in 0..<recordCount {
                let offset = 6 + index * 12
                guard offset + 12 <= count else { break }
                let nameID = UInt16(word(offset + 6))
                guard includeNameID(nameID) else { continue }
                let start = base + word(offset + 10); let length = word(offset + 8)
                guard start <= count, length <= count - start else {
                    if requireComplete { throw NameTableError.malformed }
                    continue
                }
                let platform = word(offset); let encoding = word(offset + 2)
                let stringEncoding: String.Encoding
                if platform == 0 || (platform == 3 && (encoding == 0 || encoding == 1 || encoding == 10)) {
                    stringEncoding = .utf16BigEndian
                } else if platform == 1 {
                    let mac: CFStringEncoding
                    switch encoding {
                    case 0: mac = CFStringBuiltInEncodings.macRoman.rawValue
                    case 1: mac = CFStringEncoding(CFStringEncodings.macJapanese.rawValue)
                    case 2: mac = CFStringEncoding(CFStringEncodings.macChineseTrad.rawValue)
                    case 3: mac = CFStringEncoding(CFStringEncodings.macKorean.rawValue)
                    case 25: mac = CFStringEncoding(CFStringEncodings.macChineseSimp.rawValue)
                    default: continue
                    }
                    stringEncoding = String.Encoding(
                        rawValue: CFStringConvertEncodingToNSStringEncoding(mac))
                } else {
                    continue
                }
                let sliceStart = dataStart + start
                guard length > 0 else { continue }
                if requireComplete && stringEncoding == .utf16BigEndian && !length.isMultiple(of: 2) {
                    throw NameTableError.malformed
                }
                guard let value = String(data: data[sliceStart..<(sliceStart + length)], encoding: stringEncoding)
                else {
                    if requireComplete { throw NameTableError.malformed }
                    continue
                }
                guard !value.isEmpty else { continue }
                body(
                    .init(
                        platformID: UInt16(platform), encodingID: UInt16(encoding),
                        languageID: UInt16(word(offset + 4)), nameID: nameID, value: value))
            }
        }
    }
    public func strings(nameID: UInt16) -> [String] {
        var seen: Set<String> = []
        return records.filter { $0.nameID == nameID }.compactMap { seen.insert($0.value).inserted ? $0.value : nil }
    }
    public func preferred(nameID: UInt16) -> String? {
        let candidates = records.filter { $0.nameID == nameID }
        for (platform, encoding, language): (UInt16, UInt16, UInt16) in [(3, 1, 0x409), (3, 10, 0x409), (1, 0, 0)] {
            if let record = candidates.first(where: {
                $0.platformID == platform && $0.encodingID == encoding && $0.languageID == language
            }) {
                return record.value
            }
        }
        return candidates.first?.value
    }
    public static func tables(forFontAt url: URL) -> [NameTable] {
        let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] ?? []
        var seen: Set<Data> = []
        return descriptors.compactMap { descriptor in
            let font = CTFontCreateWithFontDescriptor(descriptor, 0, nil)
            guard let data = CTFontCopyTable(font, CTFontTableTag(kCTFontTableName), []) as Data?,
                seen.insert(data).inserted
            else { return nil }
            return try? NameTable(data: data)
        }
    }
}
