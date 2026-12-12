import Foundation

extension Recipe {
    public func glyphsNeeded() -> Int {
        glyphsNeeded(plan: nil)
    }

    private func glyphsNeeded(plan existingPlan: Plan?) -> Int {
        guard let main else { return 0 }
        guard materials.count > 1 else { return main.glyphCount }
        let plan = existingPlan ?? plan()
        return main.glyphCount
            + materials.enumerated().dropFirst().reduce(0) { sum, pair in
                sum + GlyphBudget.faceGlyphShare(pair.element.face, assigned: plan.assignments[pair.offset].count)
            }
    }

    public func suggestions(
        in catalog: FaceCatalog, limit: Int = 3, preferences: PlatformPreferences = .macOS,
        analysis: RecipeAnalysis? = nil
    ) -> [FaceRecord] {
        guard limit > 0, let inputs = suggestionInputs(analysis: analysis) else { return [] }
        return Suggestions.suggestMaterials(
            missing: CodepointSet(inputs.missing.map(\.value)), candidates: catalog.faces, main: main, limit: limit,
            excluding: Set(keys), mainGlyphs: inputs.mainGlyphs,
            preferred: preferences.entries(for: Languages.languagesForMissing(inputs.missing).map(\.id)))
    }

    public func suggestions(
        for language: LanguageID, in catalog: FaceCatalog, limit: Int = 3,
        preferences: PlatformPreferences = .macOS, analysis: RecipeAnalysis? = nil
    ) -> [FaceRecord] {
        guard limit > 0, let inputs = suggestionInputs(analysis: analysis) else { return [] }
        let candidates =
            language == .any
            ? catalog.faces
            : catalog.faces.filter {
                Languages.coversWell($0, Languages.language(language))
            }
        return Suggestions.suggestMaterials(
            missing: CodepointSet(inputs.missing.map(\.value)), candidates: candidates, main: main,
            limit: limit, excluding: Set(keys), mainGlyphs: inputs.mainGlyphs,
            preferred: preferences.entries(for: [language]))
    }

    private func suggestionInputs(analysis: RecipeAnalysis?) -> (missing: [Unicode.Scalar], mainGlyphs: Int)? {
        if let analysis, analysis.source == self, analysis.source.sampleText.utf8.elementsEqual(sampleText.utf8) {
            let missing = analysis.missingSampleCharacters
            guard !missing.isEmpty else { return nil }
            return (missing, glyphsNeeded(plan: analysis.plan))
        }
        let mix = mix()
        let missing = mix.missingCharacters(in: sampleText)
        guard !missing.isEmpty else { return nil }
        let mainGlyphs = materials.count > 1 ? glyphsNeeded(plan: mix.plan()) : (main?.glyphCount ?? 0)
        return (missing, mainGlyphs)
    }

    @discardableResult public mutating func applyRealWeights(
        in catalog: FaceCatalog, plan existingPlan: Plan? = nil
    ) -> [WeightSwap] {
        let plan = existingPlan ?? plan()
        var swaps: [WeightSwap] = []
        for index in materials.indices {
            let material = materials[index]
            guard material.isAvailable, let weight = material.weight ?? defaultWeight,
                let face = Smart.nearestRealWeight(
                    for: material.face, requested: weight, mustCover: plan.assignments[index], in: catalog,
                    excluding: Set(keys).subtracting([material.key]))
            else { continue }
            if replace(material.key, with: face, keepAdjustments: true) {
                let delta = weight - face.weightClass
                swaps.append(
                    .init(
                        index: index, from: material.face, to: face, requestedWeight: weight,
                        remainingSyntheticBold: face.hasWeightAxis || delta < 50 ? 0 : min(delta, 500)))
            }
        }
        return swaps
    }

    public func weightNotes() -> [WeightNote] {
        materials.enumerated().compactMap { index, material in
            guard material.isAvailable, !material.face.hasWeightAxis, let weight = material.weight ?? defaultWeight
            else { return nil }
            let delta = weight - material.face.weightClass
            if delta >= 50 { return .syntheticBold(index: index, delta: min(delta, 500)) }
            return delta <= -50 ? .cannotMakeLighter(index: index) : nil
        }
    }
}
