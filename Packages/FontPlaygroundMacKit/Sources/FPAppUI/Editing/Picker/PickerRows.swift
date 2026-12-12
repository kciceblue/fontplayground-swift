import FPCore
import Foundation
import os

struct PickerRowID: Hashable { var section: PickerSection; var text: String; var faceKey: FaceKey? }
enum PickerSection: Hashable { case suggested, all, unshapable }
struct Header: Equatable { var section: PickerSection; var title: String; var accessibilityLabel: String }
struct FamilyRow: Equatable {
    var section: PickerSection
    var family: String
    var face: FaceRecord
    var styles: [FaceRecord]
    var nativeName: String
    var inRecipe: Bool
    var unavailableReason: String?
}
enum PickerRow: Identifiable, Equatable {
    case header(Header), family(FamilyRow)
    var id: PickerRowID {
        switch self {
        case .header(let header): .init(section: header.section, text: header.title, faceKey: nil)
        case .family(let row):
            .init(section: row.section, text: row.family, faceKey: row.section == .suggested ? row.face.key : nil)
        }
    }
    var isSelectable: Bool { if case .family(let row) = self { row.unavailableReason == nil } else { false } }
    var familyRow: FamilyRow? { if case .family(let row) = self { row } else { nil } }
}

enum PickerRows {
    struct Result: Equatable { var rows: [PickerRow]; var listedFamilyCount: Int; var unshapableCount: Int }
    struct Index {
        let families: [String: [FaceRecord]]
        let familyByKey: [FaceKey: String]
        let haystacks: [String: String]
        let familyOrder: [String]
        let visibleFaceCount: Int
        init(_ catalog: [FaceRecord]) {
            var familyByKey: [FaceKey: String] = [:]
            familyByKey.reserveCapacity(catalog.count)
            var visible = 0
            for face in catalog {
                familyByKey[face.key] = face.family
                if !PickerRows.isHidden(face) && !face.suspiciousCoverage {
                    visible += 1
                }
            }
            self.familyByKey = familyByKey
            visibleFaceCount = visible
            families = Dictionary(grouping: catalog.filter(eligible), by: \.family)
            haystacks = families.mapValues {
                Self.fold(([$0[0].family] + $0.flatMap(\.localNames)).joined(separator: "\n"))
            }
            familyOrder = families.keys.sorted {
                let order = $0.compare($1, options: [.caseInsensitive, .numeric])
                return order == .orderedSame ? $0 < $1 : order == .orderedAscending
            }
        }
        static func fold(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
        }
    }
    struct Prepared {
        let index: Index
        let language: Language
        let suggested: [PickerRow]
        let all: [PickerRow]
        let unshapable: [PickerRow]
        let listedFamilyCount: Int
        let unshapableCount: Int
        func filter(query: String, showsUnshapable: Bool, locale: Locale) -> Result {
            let query = Index.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
            func matches(_ row: PickerRow) -> Bool {
                guard !query.isEmpty else { return true }
                guard let family = row.familyRow?.family else { return false }
                return index.haystacks[family]?.contains(query) == true
            }
            let matchedSuggested = Array(suggested.lazy.filter(matches).prefix(3))
            let matchedAll = query.isEmpty ? all : all.filter(matches)
            let matchedUnshapable: [PickerRow] =
                showsUnshapable ? (query.isEmpty ? unshapable : unshapable.filter(matches)) : []
            var rows: [PickerRow] = []
            func append(_ values: [PickerRow], section: PickerSection, title: String) {
                guard !values.isEmpty else { return }
                rows.append(
                    .header(
                        .init(
                            section: section, title: title,
                            accessibilityLabel: PickerText.headerAccessibilityLabel(title))))
                rows += values
            }
            append(matchedSuggested, section: .suggested, title: PickerText.suggested)
            append(
                matchedAll, section: .all,
                title: PickerText.all(language: language, count: matchedAll.count, locale: locale))
            append(
                matchedUnshapable, section: .unshapable,
                title: PickerText.unshapable(
                    language: language, count: matchedUnshapable.count, locale: locale, checkbox: false))
            return .init(rows: rows, listedFamilyCount: listedFamilyCount, unshapableCount: unshapableCount)
        }
    }
    static func isHidden(_ face: FaceRecord) -> Bool {
        // UI-1/CATALOG-2: defend against records from older scanners as well as today's catalog filter.
        face.hidden || face.family.hasPrefix(".") || face.postscriptName?.hasPrefix(".") == true
            || face.family == "LastResort" || face.family == "System Font"
    }
    static func eligible(_ face: FaceRecord) -> Bool { face.supported && !face.suspiciousCoverage && !isHidden(face) }
    static func canShape(_ face: FaceRecord, language: Language) -> Bool {
        guard let groups = face.shapesGroups else { return true }
        return language.groups.filter(\.needsShaping).allSatisfy { groups.contains($0) }
    }
    static func prepare(index: Index, language: Language, context: PickerModel.Context) -> Prepared {
        let recipeFamilies = Set(context.recipeKeys.compactMap { index.familyByKey[$0] })
        func row(_ face: FaceRecord, styles: [FaceRecord], section: PickerSection) -> PickerRow {
            let familyFaces = index.families[face.family] ?? [face]
            return .family(
                .init(
                    section: section, family: face.family, face: face, styles: styles,
                    nativeName: face.localNames.first ?? familyFaces.lazy.flatMap(\.localNames).first ?? "",
                    inRecipe: recipeFamilies.contains(face.family),
                    unavailableReason: section == .unshapable ? PickerText.unavailable(language) : nil))
        }
        func styles(_ faces: [FaceRecord]) -> [FaceRecord] {
            faces.sorted {
                if $0.weightClass != $1.weightClass { return $0.weightClass < $1.weightClass }
                if $0.italic != $1.italic { return !$0.italic }
                return $0.style < $1.style
            }
        }
        var suggested: [PickerRow] = [], all: [PickerRow] = [], unshapable: [PickerRow] = []
        var seen: Set<FaceKey> = [], count = 0, cannotShape = 0
        for suggestion in context.suggestions {
            // Suggestions were ranked when the picker opened. Resolve each against the live eligible faces.
            if let face = index.families[suggestion.family]?.first(where: { $0.key == suggestion.key }),
                Languages.coversWell(face, language), canShape(face, language: language),
                seen.insert(face.key).inserted
            {
                suggested.append(row(face, styles: [face], section: .suggested))
            }
        }
        for family in index.familyOrder {
            let covering = index.families[family, default: []].filter { Languages.coversWell($0, language) }
            let good = covering.filter { canShape($0, language: language) }
            if !good.isEmpty {
                count += 1
                if let face = Smart.defaultFace(good, main: context.main) {
                    all.append(row(face, styles: styles(good), section: .all))
                }
            } else if !covering.isEmpty {
                cannotShape += 1
                if let face = Smart.defaultFace(covering, main: context.main) {
                    unshapable.append(row(face, styles: styles(covering), section: .unshapable))
                }
            }
        }
        return .init(
            index: index, language: language, suggested: suggested, all: all, unshapable: unshapable,
            listedFamilyCount: count, unshapableCount: cannotShape)
    }
    static func build(
        catalog: [FaceRecord], language: Language, query: String, context: PickerModel.Context,
        showsUnshapable: Bool, locale: Locale, index: Index? = nil
    ) -> Result {
        let signposter = OSSignposter(subsystem: "io.github.kciceblue.fontplayground", category: "Picker")
        let interval = signposter.beginInterval("PickerRows")
        defer { signposter.endInterval("PickerRows", interval) }
        let index = index ?? Index(catalog)
        return prepare(index: index, language: language, context: context).filter(
            query: query, showsUnshapable: showsUnshapable, locale: locale)
    }
}
