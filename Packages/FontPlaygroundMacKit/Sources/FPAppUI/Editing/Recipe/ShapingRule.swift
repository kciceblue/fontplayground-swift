import FPCore

enum ShapingRule {
    static func canShape(_ face: FaceRecord, language: Language) -> Bool {
        guard let shapes = face.shapesGroups else { return true }
        return language.groups.filter(\.needsShaping).allSatisfy { shapes.contains($0) }
    }
    static func problems(
        for face: FaceRecord, index: Int, visibleScalars: [Unicode.Scalar], analysis: RecipeAnalysis
    ) -> [ShapingProblem] {
        guard let shapes = face.shapesGroups else { return [] }
        return ScriptGroup.allCases.compactMap { group in
            guard group.needsShaping, !shapes.contains(group), let id = group.language,
                analysis.problems.contains(.cannotShape(index: index, group: group))
                    || (!face.unshaped.isEmpty
                        && visibleScalars.contains(where: {
                            ScriptGroup.of($0) == group && face.unshaped.contains($0.value)
                        }))
            else { return nil }
            let language = Languages.language(id)
            return .init(
                group: group, language: language,
                text: RecipeText.shapingProblem(family: face.family, language: language),
                buttonTitle: RecipeText.promptButtonTitle(language))
        }
    }
    static func problems(for face: FaceRecord, index: Int, recipe: Recipe, analysis: RecipeAnalysis) -> [ShapingProblem]
    {
        guard face.shapesGroups != nil else { return [] }
        return problems(
            for: face, index: index,
            visibleScalars: face.unshaped.isEmpty ? [] : TextUtil.visibleScalars(in: recipe.sampleText),
            analysis: analysis)
    }
    static func problemsByFaceKey(recipe: Recipe, analysis: RecipeAnalysis) -> [FaceKey: [ShapingProblem]] {
        let restricted = recipe.materials.enumerated().filter { $0.element.face.shapesGroups != nil }
        guard !restricted.isEmpty else { return [:] }
        let visible =
            restricted.contains { !$0.element.face.unshaped.isEmpty }
            ? TextUtil.visibleScalars(in: recipe.sampleText) : []
        var result: [FaceKey: [ShapingProblem]] = [:]
        for (index, material) in restricted {
            let items = problems(for: material.face, index: index, visibleScalars: visible, analysis: analysis)
            if !items.isEmpty { result[material.key] = items }
        }
        return result
    }
}
