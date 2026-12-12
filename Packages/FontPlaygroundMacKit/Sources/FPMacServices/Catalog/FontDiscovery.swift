import CryptoKit
import Darwin
import Foundation

enum CachedFileIdentity: Hashable, Sendable {
    case found(DiscoveredFileStamp.Identity)
    case missing
    var identity: DiscoveredFileStamp.Identity? {
        switch self {
        case .found(let value): value
        case .missing: nil
        }
    }
}
final class PathStatCache: @unchecked Sendable {
    private let lock = NSLock()
    private let statPath: FolderWalker.StatFunction
    private var entries: [String: PathStatResult] = [:]
    init(statPath: @escaping FolderWalker.StatFunction = FolderWalker.defaultStat) {
        self.statPath = statPath
    }
    func invalidate(_ paths: Set<String>) {
        lock.withLock {
            for path in paths { entries.removeValue(forKey: path) }
        }
    }
    func stat(_ path: String) -> PathStatResult {
        if let cached = lock.withLock({ entries[path] }) { return cached }
        let value = statPath(path)
        lock.withLock { entries[path] = value }
        return value
    }
}
struct DiscoveredFile: Hashable, Sendable {
    var path: String
    var origin: FaceOrigin
    var stamp: DiscoveredFileStamp
    var registeredPostscriptNames: [String]
    var alternatePaths: Set<String> = []
}
struct DiscoveryResult: Sendable {
    var files: [DiscoveredFile] = []
    var skipped: [(path: String, reason: SkipReason)] = []
    var issues: [CatalogIssue] = []
    var registeredFaces: [RegisteredFaceInfo] = []
    var menuVisible: Set<String> = []
    var registryIdentities: [String: CachedFileIdentity] = [:]
    var changeFingerprint: String = ""
}
struct FontDiscovery: Sendable {
    let registry: any SystemFontRegistry
    let configuration: CatalogConfiguration
    var statPath: FolderWalker.StatFunction = FolderWalker.defaultStat
    func discover(
        extraFolders: [URL], registrySnapshot: RegistrySnapshot? = nil, statCache: PathStatCache? = nil
    ) -> DiscoveryResult {
        let snapshot = registrySnapshot ?? registry.registrySnapshot()
        let cache = statCache ?? PathStatCache(statPath: statPath)
        var result = DiscoveryResult(registeredFaces: snapshot.registeredFaces, menuVisible: snapshot.menuVisible)
        var candidates: [(url: URL, names: [String], walkedStamp: DiscoveredFileStamp?)] = snapshot.registeredFontFiles
            .map {
                (URL(fileURLWithPath: $0.path), $0.postscriptNames, nil)
            }
        candidates += snapshot.registeredFaces.filter { !$0.enabled }.compactMap { face in
            face.path.map { (URL(fileURLWithPath: $0), [], nil) }
        }
        let allFolders = configuration.standardFolders + extraFolders
        // The notification baseline belongs to this enumeration. Later file changes must
        // still compare different, even if we see their new stamps during the walk.
        result.changeFingerprint = Self.computeFingerprint(
            paths: snapshot.fingerprintPaths, disabledNames: snapshot.disabledNames, folders: allFolders,
            stampForPath: { cache.stat($0).stamp })
        // A mixed folder may have millions of unrelated files. Retain only stamps another pass will need.
        let reused = Set(
            candidates.map { $0.url.path } + snapshot.registeredFaces.compactMap(\.path) + allFolders.map(\.path))
        let walker = FolderWalker(homeDirectory: configuration.homeDirectory) { path in
            reused.contains(path) ? cache.stat(path) : statPath(path)
        }
        var fontDirectories: [String: DiscoveredFileStamp] = [:]
        for (folder, report) in configuration.standardFolders.map({ ($0, false) }) + extraFolders.map({ ($0, true) }) {
            let walked = walker.walk(folder, reportMissingRoot: report)
            fontDirectories.merge(walked.fontDirectories) { first, _ in first }
            candidates += walked.stampedFiles.map { ($0.url, [], $0.stamp) }
            result.skipped += walked.skipped.map { ($0.url.path, $0.reason) }
            result.issues += walked.issues
        }
        // Earlier roots can change during a long walk. Revalidate only affected paths, including
        // their registry entries, before trusting a cached stamp for a file that may be gone.
        let changed = Set(fontDirectories.compactMap { path, stamp in statPath(path).stamp != stamp ? path : nil })
        var invalidated: Set<String> = []
        if !changed.isEmpty {
            for candidate in candidates where changed.contains(candidate.url.deletingLastPathComponent().path) {
                invalidated.insert(candidate.url.path)
            }
            cache.invalidate(invalidated)
        }
        var registeredIDs: Set<DiscoveredFileStamp.Identity> = []
        var positions: [DiscoveredFileStamp.Identity: Int] = [:]
        var locations: [String: Bool] = [:]
        var failed: Set<String> = []
        for candidate in candidates {
            let path = candidate.url.path
            let outcome =
                invalidated.contains(path)
                ? cache.stat(path) : candidate.walkedStamp.map(PathStatResult.regular) ?? cache.stat(path)
            guard case .regular(let stamp) = outcome else {
                // A listed path can vanish, lose access or stop being a file before this stat; a refresh must say
                // so rather than prune its faces silently.
                if failed.insert(path).inserted {
                    switch outcome {
                    case .failed(let status, let error):
                        result.issues.append(Self.discoveryFailure(path, status: status, errno: error))
                    case .directory, .other:
                        result.issues.append(Self.discoveryFailure(path, status: 0, errno: 0))
                    case .regular:
                        break
                    }
                }
                continue
            }
            if candidate.walkedStamp == nil { registeredIDs.insert(stamp.identity) }
            if let index = positions[stamp.identity] {
                if result.files[index].path != path { result.files[index].alternatePaths.insert(path) }
                var seen = Set(result.files[index].registeredPostscriptNames)
                result.files[index].registeredPostscriptNames += candidate.names.filter { seen.insert($0).inserted }
                continue
            }
            let parent = candidate.url.deletingLastPathComponent().path
            let user =
                locations[parent]
                ?? DiscoveredFileStamp.inside(
                    candidate.url, folder: configuration.userFontsFolder,
                    resolveIdentity: { cache.stat($0).stamp?.identity })
            locations[parent] = user
            positions[stamp.identity] = result.files.count
            result.files.append(
                .init(
                    path: path,
                    origin: .classify(
                        path: path, isInsideUserFolder: user, isRegistered: registeredIDs.contains(stamp.identity)),
                    stamp: stamp, registeredPostscriptNames: candidate.names))
        }
        var registryIdentities: [String: CachedFileIdentity] = [:]
        for face in snapshot.registeredFaces {
            guard let path = face.path, registryIdentities[path] == nil else { continue }
            if let identity = cache.stat(path).stamp?.identity {
                registryIdentities[path] = .found(identity)
            } else {
                registryIdentities[path] = .missing
            }
        }
        result.registryIdentities = registryIdentities
        // Aliased roots may report the same skipped entry more than once.
        var skipped: Set<String> = []
        result.skipped = result.skipped.filter { skipped.insert($0.path + "|" + $0.reason.rawValue).inserted }
        return result
    }
    static func computeFingerprint(
        paths: [String], disabledNames: [String], folders: [URL], stampForPath: (String) -> DiscoveredFileStamp?
    ) -> String {
        var lines = paths.sorted().map { path in
            guard let stamp = stampForPath(path) else { return "\(path)|-1|-1" }
            return "\(path)|\(stamp.size)|\(stamp.mtime)"
        }
        lines += folders.map { "\($0.path)|\(stampForPath($0.path)?.mtime ?? -1)" }
        lines += disabledNames.sorted()
        return SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func discoveryFailure(_ path: String, status: Int32, errno error: Int32) -> CatalogIssue {
        if status != 0 && error == ENOENT {
            return .unreadable(path: path, code: "not_found", message: "File not found.")
        }
        if status == 0 { return .unreadable(path: path, code: "io_error", message: "Not a regular file.") }
        return .unreadable(path: path, code: "io_error", message: String(cString: strerror(error)) + ".")
    }
    enum FormatProbe: Equatable, Sendable {
        case sfnt, other
        case unreadable(errno: Int32)
    }
    /// Sniffs the first four bytes. A file that cannot be opened or read gets no format verdict (review M2): calling a
    /// font the user cannot read "unsupported" would send them looking at the wrong problem.
    static func probeFormat(_ path: String) -> FormatProbe {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return .unreadable(errno: errno) }
        defer { close(descriptor) }
        var bytes: [UInt8] = [0, 0, 0, 0]
        var count = 0
        while count < bytes.count {
            let got = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress! + count, 4 - count) }
            if got > 0 {
                count += got
            } else if got == 0 {
                break
            } else {
                let code = errno
                if code != EINTR { return .unreadable(errno: code) }
            }
        }
        // Shorter than any sfnt header: not a font, whatever its extension says.
        guard count == bytes.count else { return .other }
        let magic = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return MacServicesConstants.sfntMagics.contains(magic) ? .sfnt : .other
    }
}
