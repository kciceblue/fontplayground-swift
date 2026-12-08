import Foundation

extension Recipe {
    @TaskLocal public static var forgeSpecObserver: (@Sendable () -> Void)?

    public func scriptRules() -> [ScriptGroup: Int] {
        RuleResolver.resolveRules(
            order: keys, pins: pins,
            counts: Dictionary(uniqueKeysWithValues: materials.map { ($0.key, RuleResolver.counts(for: $0)) }))
    }

    public func mix() -> Mix {
        mix(scriptRules: scriptRules())
    }

    func mix(scriptRules rules: [ScriptGroup: Int]) -> Mix {
        Mix(
            fonts: materials.map {
                MixFont(
                    face: $0.face, weight: $0.weight ?? defaultWeight, scale: $0.scale ?? defaultScale,
                    isAvailable: $0.isAvailable)
            }, rules: rules, baseIndex: baseIndex ?? 0)
    }

    public func mix(trying face: FaceRecord, replacing: FaceKey? = nil, for language: LanguageID? = nil) -> Mix {
        var trial = self
        if let replacing, contains(replacing) {
            trial.replace(replacing, with: face)
        } else {
            trial.add(face, for: language)
        }
        return trial.mix()
    }

    public func forgeSpec() -> ForgeSpec {
        forgeSpec(scriptRules: scriptRules())
    }

    func forgeSpec(scriptRules rules: [ScriptGroup: Int]) -> ForgeSpec {
        Self.forgeSpecObserver?()
        return ForgeSpec(
            materials: materials.map {
                ForgeSpec.MaterialSpec(
                    path: $0.face.path, index: $0.face.index, weight: $0.weight, scale: $0.scale,
                    expect: .init(postscriptName: $0.face.postscriptName, size: $0.face.size, mtime: $0.face.mtime))
            }, baseIndex: baseIndex ?? 0, scriptRules: rules, defaultWeight: defaultWeight,
            defaultScale: defaultScale, familyName: names.family, styleName: names.style)
    }

    public func forgeRequest(outputPath: String) -> ForgeRequest {
        ForgeRequest(spec: forgeSpec(), outputPath: outputPath)
    }
    public func missingSampleCharacters() -> [Unicode.Scalar] { mix().missingCharacters(in: sampleText) }
    public func plan() -> Plan { mix().plan() }
}
