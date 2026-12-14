import Foundation

public enum RecipeAnalysisStage: Sendable, Equatable {
    case unchanged
    case sampleTextOnly
    case adjustmentsOrNames
    case full
}

extension Recipe {
    public func analysisStage(from old: Recipe) -> RecipeAnalysisStage {
        if self == old && sampleText.utf8.elementsEqual(old.sampleText.utf8) { return .unchanged }
        if materials == old.materials && baseKey == old.baseKey && pins == old.pins
            && defaultWeight == old.defaultWeight && defaultScale == old.defaultScale && names == old.names
        {
            return .sampleTextOnly
        }
        if hasSamePlanInputs(as: old) {
            return .adjustmentsOrNames
        }
        return .full
    }

    public func analyze() -> RecipeAnalysis {
        let rules = scriptRules()
        let mix = mix(scriptRules: rules), plan = mix.plan()
        let spec = forgeSpec(scriptRules: rules)
        let tallies = plan.tallies()
        let estimate = materials.isEmpty ? 0 : GlyphBudget.estimate(faces: materials.map(\.face), plan: plan)
        let warning: GlyphWarning? =
            estimate > GlyphBudget.maxGlyphs
            ? .overLimit(estimate: estimate)
            : estimate > GlyphBudget.warnAt ? .nearLimit : nil
        let problems = buildProblems(scriptRules: rules, forgeSpec: spec, glyphEstimate: estimate)
        return RecipeAnalysis(
            source: self,
            mix: mix, plan: plan, forgeSpec: spec, tallies: tallies, glyphEstimate: estimate, glyphWarning: warning,
            problems: problems, missingSampleCharacters: mix.missingCharacters(in: sampleText))
    }

    public func analyze(reusing previous: RecipeAnalysis, from old: Recipe) -> RecipeAnalysis {
        // Incremental reuse is valid only for a matched pair. Never relabel another recipe's plan.
        guard previous.matches(old) else { return analyze() }
        switch analysisStage(from: old) {
        case .unchanged:
            return previous
        case .sampleTextOnly:
            return RecipeAnalysis(
                source: self,
                mix: previous.mix, plan: previous.plan, forgeSpec: previous.forgeSpec, tallies: previous.tallies,
                glyphEstimate: previous.glyphEstimate, glyphWarning: previous.glyphWarning,
                problems: previous.problems,
                missingSampleCharacters: previous.mix.missingCharacters(in: sampleText))
        case .adjustmentsOrNames:
            let rules = previous.mix.rules
            let mix = mix(scriptRules: rules)
            let spec = forgeSpec(scriptRules: rules)
            let problems = buildProblems(scriptRules: rules, forgeSpec: spec, glyphEstimate: previous.glyphEstimate)
            let missing =
                sampleText.utf8.elementsEqual(old.sampleText.utf8)
                ? previous.missingSampleCharacters
                : mix.missingCharacters(in: sampleText)
            return RecipeAnalysis(
                source: self,
                mix: mix, plan: previous.plan, forgeSpec: spec, tallies: previous.tallies,
                glyphEstimate: previous.glyphEstimate, glyphWarning: previous.glyphWarning,
                problems: problems, missingSampleCharacters: missing)
        case .full:
            return analyze()
        }
    }

    private func hasSamePlanInputs(as other: Recipe) -> Bool {
        baseKey == other.baseKey && pins == other.pins && materials.count == other.materials.count
            && zip(materials, other.materials).allSatisfy { lhs, rhs in
                lhs.face == rhs.face && lhs.availability == rhs.availability
            }
    }

    private func buildProblems(
        scriptRules rules: [ScriptGroup: Int], forgeSpec spec: ForgeSpec, glyphEstimate estimate: Int
    ) -> [RecipeProblem] {
        guard !materials.isEmpty else { return [.empty] }
        var problems: [RecipeProblem] = []
        for (index, material) in materials.enumerated() where !material.isAvailable {
            problems.append(.materialUnavailable(index: index, material.availability))
        }
        problems += SpecValidation.problems(spec, faces: materials.map(\.face))
        // ENGINE-2 / S7: inspect explicit rules and raw coverage. A plan already excludes unshaped scalars.
        for group in ScriptGroup.allCases where group.needsShaping {
            guard let index = rules[group], materials.indices.contains(index), materials[index].isAvailable
            else { continue }
            let face = materials[index].face
            if let shapes = face.shapesGroups, !shapes.contains(group),
                !face.coverage.intersection(ScriptGroup.codepoints(of: group)).isEmpty
            {
                problems.append(.cannotShape(index: index, group: group))
            }
        }
        if estimate > GlyphBudget.maxGlyphs { problems.append(.glyphLimit(estimate: estimate)) }
        return problems
    }
}
