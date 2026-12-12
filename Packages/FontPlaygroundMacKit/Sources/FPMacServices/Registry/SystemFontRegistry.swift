import CoreText
import Foundation

public struct RegisteredFontFile: Hashable, Sendable {
    public var path: String
    public var postscriptNames: [String]
    public init(path: String, postscriptNames: [String]) { self.path = path; self.postscriptNames = postscriptNames }
}
public struct RegisteredFaceInfo: Hashable, Sendable {
    public var postscriptName: String
    public var path: String?
    public var priority: Int
    public var enabled: Bool
    public var familyName: String
    public init(postscriptName: String, path: String?, priority: Int, enabled: Bool, familyName: String = "") {
        self.postscriptName = postscriptName; self.path = path; self.priority = priority; self.enabled = enabled
        self.familyName = familyName
    }
}
public protocol SystemFontRegistry: Sendable {
    func registeredFontFiles() -> [RegisteredFontFile]
    func menuVisiblePostScriptNames() -> Set<String>
    func registeredFaces(includeDisabled: Bool) -> [RegisteredFaceInfo]
}
struct RegistrySnapshot: Sendable {
    var registeredFontFiles: [RegisteredFontFile]
    var registeredFaces: [RegisteredFaceInfo]
    var menuVisible: Set<String>
    var fingerprintPaths: [String]
    var disabledNames: [String]
}
extension SystemFontRegistry {
    func registrySnapshot() -> RegistrySnapshot {
        if let coreText = self as? CoreTextFontRegistry {
            return coreText.snapshot()
        }
        let files = registeredFontFiles()
        let faces = registeredFaces(includeDisabled: true)
        let menuVisible = menuVisiblePostScriptNames()
        return RegistrySnapshot(
            registeredFontFiles: files, registeredFaces: faces, menuVisible: menuVisible,
            fingerprintPaths: files.map(\.path), disabledNames: faces.filter { !$0.enabled }.map(\.postscriptName))
    }
}
public struct CoreTextFontRegistry: SystemFontRegistry {
    struct Hooks: Sendable {
        var includePath: (@Sendable (String) -> Bool)?
        var onCopyAvailableFontURLs: (@Sendable () -> Void)?
        var onCreateAvailableCollection: (@Sendable (Bool) -> Void)?
        var onCopyAvailablePostScriptNames: (@Sendable () -> Void)?
    }
    private let hooks: Hooks
    public init() { self.hooks = Hooks() }
    init(hooks: Hooks) { self.hooks = hooks }
    public func registeredFontFiles() -> [RegisteredFontFile] {
        files(from: descriptors(includeDisabled: false))
    }
    func snapshot() -> RegistrySnapshot {
        snapshot(
            urls: availableFontURLs(), descriptors: descriptors(includeDisabled: true),
            menuVisible: menuVisiblePostScriptNames())
    }
    func snapshot(urls: [URL], descriptors: [CTFontDescriptor], menuVisible: Set<String>) -> RegistrySnapshot {
        var files: [RegisteredFontFile] = []
        var indexes: [Data: Int] = [:]
        var standardized: [String: String] = [:]
        var faces: [RegisteredFaceInfo] = []
        var disabledNames: [String] = []
        func addFile(path: String, name: String?) {
            guard hooks.includePath?(path) != false else { return }
            let key = Data(path.utf8)
            let index: Int
            if let existing = indexes[key] {
                index = existing
            } else {
                index = files.count; indexes[key] = index; files.append(.init(path: path, postscriptNames: []))
            }
            if let name, !name.isEmpty, !files[index].postscriptNames.contains(name) {
                files[index].postscriptNames.append(name)
            }
        }
        for url in urls where url.isFileURL {
            let fragment = url.fragment(percentEncoded: false) ?? ""
            let name =
                fragment.hasPrefix("postscript-name=")
                ? String(fragment.dropFirst("postscript-name=".count)) : nil
            addFile(path: standardPath(url, cache: &standardized), name: name)
        }
        for descriptor in descriptors {
            let enabled =
                (CTFontDescriptorCopyAttribute(descriptor, kCTFontEnabledAttribute) as? NSNumber)?.boolValue ?? true
            let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String
            let url = CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute) as? URL
            let path = url.flatMap { $0.isFileURL ? standardPath($0, cache: &standardized) : nil }
            if let path, hooks.includePath?(path) == false { continue }
            if enabled {
                if let path { addFile(path: path, name: name) }
            } else if let name {
                disabledNames.append(name)
            }
            if let name {
                faces.append(
                    .init(
                        postscriptName: name, path: path,
                        priority: (CTFontDescriptorCopyAttribute(descriptor, kCTFontPriorityAttribute) as? NSNumber)?
                            .intValue ?? 0,
                        enabled: enabled,
                        familyName: CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String
                            ?? ""))
            }
        }
        return RegistrySnapshot(
            registeredFontFiles: files, registeredFaces: faces, menuVisible: menuVisible,
            fingerprintPaths: files.map(\.path), disabledNames: disabledNames)
    }
    // Fingerprints need paths, not every face name. Inspect enabled status only once per descriptor.
    func fingerprintSnapshot() -> (paths: [String], disabledNames: [String]) {
        fingerprintSnapshot(urls: availableFontURLs(), descriptors: descriptors(includeDisabled: true))
    }
    func fingerprintSnapshot(urls: [URL], descriptors: [CTFontDescriptor]) -> (paths: [String], disabledNames: [String])
    {
        var paths: [String] = []
        var seen: Set<Data> = []
        var standardized: [String: String] = [:]
        var disabledNames: [String] = []
        func add(_ url: URL) {
            guard url.isFileURL else { return }
            let path = standardPath(url, cache: &standardized)
            if seen.insert(Data(path.utf8)).inserted { paths.append(path) }
        }
        for url in urls { add(url) }
        for descriptor in descriptors {
            if (CTFontDescriptorCopyAttribute(descriptor, kCTFontEnabledAttribute) as? NSNumber)?.boolValue == false {
                if let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String {
                    disabledNames.append(name)
                }
            } else if let url = CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute) as? URL {
                add(url)
            }
        }
        return (paths, disabledNames)
    }
    private func files(from descriptors: [CTFontDescriptor]) -> [RegisteredFontFile] {
        var result: [RegisteredFontFile] = []
        var indexes: [Data: Int] = [:]
        var paths: [String: String] = [:]
        func add(path: String, name: String?) {
            let key = Data(path.utf8)
            let index: Int
            if let existing = indexes[key] {
                index = existing
            } else {
                index = result.count; indexes[key] = index; result.append(.init(path: path, postscriptNames: []))
            }
            if let name, !name.isEmpty, !result[index].postscriptNames.contains(name) {
                result[index].postscriptNames.append(name)
            }
        }
        for url in availableFontURLs() where url.isFileURL {
            let fragment = url.fragment(percentEncoded: false) ?? ""
            let name =
                fragment.hasPrefix("postscript-name=") ? String(fragment.dropFirst("postscript-name=".count)) : nil
            add(path: standardPath(url, cache: &paths), name: name)
        }
        for descriptor in descriptors {
            if let url = CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute) as? URL, url.isFileURL {
                add(
                    path: standardPath(url, cache: &paths),
                    name: CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String)
            }
        }
        return result
    }
    public func menuVisiblePostScriptNames() -> Set<String> {
        hooks.onCopyAvailablePostScriptNames?()
        return Set(CTFontManagerCopyAvailablePostScriptNames() as? [String] ?? [])
    }
    public func registeredFaces(includeDisabled: Bool) -> [RegisteredFaceInfo] {
        var paths: [String: String] = [:]
        return descriptors(includeDisabled: includeDisabled).compactMap { descriptor in
            guard let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String else {
                return nil
            }
            let url = CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute) as? URL
            return .init(
                postscriptName: name, path: url.flatMap { $0.isFileURL ? standardPath($0, cache: &paths) : nil },
                priority: (CTFontDescriptorCopyAttribute(descriptor, kCTFontPriorityAttribute) as? NSNumber)?.intValue
                    ?? 0,
                enabled: (CTFontDescriptorCopyAttribute(descriptor, kCTFontEnabledAttribute) as? NSNumber)?.boolValue
                    ?? true,
                familyName: CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String ?? "")
        }
    }
    private func availableFontURLs() -> [URL] {
        hooks.onCopyAvailableFontURLs?()
        return CTFontManagerCopyAvailableFontURLs() as? [URL] ?? []
    }
    private func standardPath(_ url: URL, cache: inout [String: String]) -> String {
        // The percent-encoded key keeps NFC and NFD apart. URL standardization removes
        // dot segments without asking the file system to normalize the path spelling.
        let key = url.path(percentEncoded: true)
        if let cached = cache[key] { return cached }
        let standard = url.standardized.path(percentEncoded: false)
        cache[key] = standard
        return standard
    }
    private func descriptors(includeDisabled: Bool) -> [CTFontDescriptor] {
        hooks.onCreateAvailableCollection?(includeDisabled)
        var options: [CFString: Any] = [kCTFontCollectionDisallowAutoActivationOption: true]
        if includeDisabled { options[kCTFontCollectionIncludeDisabledFontsOption] = true }
        let collection = CTFontCollectionCreateFromAvailableFonts(options as CFDictionary)
        return CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor] ?? []
    }
}

// Enabled descriptor names are already captured by files(from:). Only disabled
// descriptors need separate location and family information for conflict checks.
protocol NameRegistrationSource: SystemFontRegistry {
    func nameRegistrations() -> (files: [RegisteredFontFile], faces: [RegisteredFaceInfo])
}
extension CoreTextFontRegistry: NameRegistrationSource {
    func nameRegistrations() -> (files: [RegisteredFontFile], faces: [RegisteredFaceInfo]) {
        var enabled: [CTFontDescriptor] = []
        var disabled: [RegisteredFaceInfo] = []
        var paths: [String: String] = [:]
        for descriptor in descriptors(includeDisabled: true) {
            guard (CTFontDescriptorCopyAttribute(descriptor, kCTFontEnabledAttribute) as? NSNumber)?.boolValue == false
            else {
                enabled.append(descriptor)
                continue
            }
            let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String ?? ""
            let url = CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute) as? URL
            disabled.append(
                .init(
                    postscriptName: name, path: url.flatMap { $0.isFileURL ? standardPath($0, cache: &paths) : nil },
                    priority: (CTFontDescriptorCopyAttribute(descriptor, kCTFontPriorityAttribute) as? NSNumber)?
                        .intValue ?? 0,
                    enabled: false,
                    familyName: CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String ?? ""))
        }
        return (files(from: enabled), disabled)
    }
}
