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
struct RegistryIdentities: Sendable {
    private var values: [Data: CachedFileIdentity] = [:]
    var keys: [String] { values.keys.map { String(decoding: $0, as: UTF8.self) } }
    subscript(path: String) -> CachedFileIdentity? {
        get { values[Data(path.utf8)] }
        set { values[Data(path.utf8)] = newValue }
    }
}
final class PathStatCache {
    let statPath: FolderWalker.StatFunction
    // Swift String keys collapse canonically equivalent spellings. Only stat can tell
    // whether the volume treats them as the same file.
    private var entries: [Data: PathStatResult] = [:]
    init(statPath: @escaping FolderWalker.StatFunction) { self.statPath = statPath }
    func invalidate() { entries.removeAll(keepingCapacity: true) }
    func stat(_ path: String) -> PathStatResult {
        let key = Data(path.utf8)
        if let cached = entries[key] { return cached }
        let value = statPath(path)
        entries[key] = value
        return value
    }
}
struct DiscoveredFile: Hashable, Sendable {
    var path: String
    var origin: FaceOrigin
    var stamp: DiscoveredFileStamp
    var registeredPostscriptNames: [String]
    // Independent of the current winner, which noteInstalled can change repeatedly.
    var spellings: [String] = []
    var orderedPaths: [String] { spellings.isEmpty ? [path] : spellings }
}
struct DiscoveryResult: Sendable {
    var files: [DiscoveredFile] = []
    var skipped: [(path: String, reason: SkipReason)] = []
    var issues: [CatalogIssue] = []
    var registeredFaces: [RegisteredFaceInfo] = []
    var menuVisible: Set<String> = []
    var registryIdentities = RegistryIdentities()
    var pathRanks: [Data: Int] = [:]
}
struct FontDiscovery: Sendable {
    let registry: any SystemFontRegistry
    let configuration: CatalogConfiguration
    var statPath: FolderWalker.StatFunction = FolderWalker.defaultStat
    struct Baseline: Sendable {
        let snapshot: RegistrySnapshot
        let fingerprint: String
    }
    func baseline(extraFolders: [URL]) -> Baseline {
        let snapshot = registry.registrySnapshot()
        let fingerprint = Self.computeFingerprint(
            paths: snapshot.fingerprintPaths, disabledNames: snapshot.disabledNames,
            folders: configuration.standardFolders + extraFolders, stampForPath: { statPath($0).stamp })
        return .init(snapshot: snapshot, fingerprint: fingerprint)
    }
    func discover(extraFolders: [URL], registrySnapshot: RegistrySnapshot? = nil) -> DiscoveryResult {
        let snapshot = registrySnapshot ?? registry.registrySnapshot()
        var result = DiscoveryResult(registeredFaces: snapshot.registeredFaces, menuVisible: snapshot.menuVisible)
        var candidates: [(path: String, names: [String], registered: Bool)] = snapshot.registeredFontFiles
            .map { ($0.path, $0.postscriptNames, true) }
        candidates += snapshot.registeredFaces.filter { !$0.enabled }.compactMap { face in
            face.path.map { ($0, [], true) }
        }
        let walker = FolderWalker(homeDirectory: configuration.homeDirectory, statPath: statPath)
        for (folder, report) in configuration.standardFolders.map({ ($0, false) }) + extraFolders.map({ ($0, true) }) {
            let walked = walker.walk(folder, reportMissingRoot: report)
            candidates += walked.files.map { ($0.path, [], false) }
            result.skipped += walked.skipped.map { ($0.url.path, $0.reason) }
            result.issues += walked.issues
        }
        // The registry baseline predates the walk. Resolve all spellings again at the same
        // point in time, before deduplication, so two aliases can legitimately diverge.
        let cache = PathStatCache(statPath: statPath)
        var registeredIDs: Set<DiscoveredFileStamp.Identity> = []
        var collisions: [(identity: DiscoveredFileStamp.Identity, path: String, names: [String])] = []
        var positions: [DiscoveredFileStamp.Identity: Int] = [:]
        var represented: Set<String> = []
        var locations: [Data: Bool] = [:]
        var failed: Set<Data> = []
        for candidate in candidates {
            let path = candidate.path
            let key = Data(path.utf8)
            if result.pathRanks[key] == nil { result.pathRanks[key] = result.pathRanks.count }
            let outcome = cache.stat(path)
            guard case .regular(let stamp) = outcome else {
                // A listed path can vanish, lose access or stop being a file before this stat; a refresh must say
                // so rather than prune its faces silently.
                if failed.insert(Data(path.utf8)).inserted {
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
            if candidate.registered { registeredIDs.insert(stamp.identity) }
            if let index = positions[stamp.identity] {
                if !result.files[index].spellings.contains(where: { $0.utf8.elementsEqual(path.utf8) }) {
                    result.files[index].spellings.append(path)
                }
                var seen = Set(result.files[index].registeredPostscriptNames)
                result.files[index].registeredPostscriptNames += candidate.names.filter { seen.insert($0).inserted }
                continue
            }
            // FaceKey and the persisted cache use Swift String equality. Report a second
            // distinct inode with a canonically equal path instead of mixing their faces.
            guard represented.insert(path).inserted else {
                collisions.append((stamp.identity, path, candidate.names))
                continue
            }
            let url = URL(fileURLWithPath: path)
            let parent = Data(url.deletingLastPathComponent().path.utf8)
            let user =
                locations[parent]
                ?? DiscoveredFileStamp.inside(
                    url, folder: configuration.userFontsFolder,
                    resolveIdentity: { cache.stat($0).stamp?.identity })
            locations[parent] = user
            positions[stamp.identity] = result.files.count
            result.files.append(
                .init(
                    path: path,
                    origin: .classify(
                        path: path, isInsideUserFolder: user, isRegistered: registeredIDs.contains(stamp.identity)),
                    stamp: stamp, registeredPostscriptNames: candidate.names, spellings: [path]))
        }
        // Another hard link can represent the file under a noncolliding spelling.
        // Its registrations still belong to that identity on hit-only refreshes.
        for item in collisions {
            if let index = positions[item.identity] {
                var seen = Set(result.files[index].registeredPostscriptNames)
                result.files[index].registeredPostscriptNames += item.names.filter { seen.insert($0).inserted }
                if !result.files[index].spellings.contains(where: { $0.utf8.elementsEqual(item.path.utf8) }) {
                    result.files[index].spellings.append(item.path)
                }
            } else if failed.insert(Data(item.path.utf8)).inserted {
                result.issues.append(Self.discoveryFailure(item.path, status: -1, errno: EEXIST))
            }
        }
        var registryIdentities = RegistryIdentities()
        let registryPaths = snapshot.registeredFontFiles.map(\.path) + snapshot.registeredFaces.compactMap(\.path)
        for path in registryPaths where registryIdentities[path] == nil {
            if case .regular(let stamp) = cache.stat(path) {
                registryIdentities[path] = .found(stamp.identity)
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
        var lines = paths.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.map { path in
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
    static func probeFormat(_ path: String, validating matches: (Darwin.stat) -> Bool = { _ in true }) -> FormatProbe {
        // A path can be replaced between enumeration and open. Never wait for a FIFO writer.
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return .unreadable(errno: errno) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return .unreadable(errno: errno) }
        guard info.st_mode & S_IFMT == S_IFREG, matches(info) else { return .unreadable(errno: EAGAIN) }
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
