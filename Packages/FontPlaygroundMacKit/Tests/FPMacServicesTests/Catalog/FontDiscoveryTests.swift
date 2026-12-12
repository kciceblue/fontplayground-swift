import Foundation
import Testing

@testable import FPMacServices

struct FontDiscoveryTests {
    @Test func catalog1CoreTextFilesOutsideTheFoldersAreDiscovered() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let outside = try f.stub("outside/A.ttf", in: f.root)
        f.registry.files = [.init(path: outside.path, postscriptNames: ["A"])]
        let store = await f.store()
        let snapshot = try await store.refresh(.incremental)
        #expect(snapshot.faces.map(\.path) == [outside.path])
        #expect(snapshot.annotations.values.first?.origin == .activated)
        let alias = f.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside.deletingLastPathComponent())
        let discovered = FontDiscovery(registry: f.registry, configuration: f.configuration).discover(extraFolders: [
            alias
        ])
        #expect(discovered.files.map(\.path) == [outside.path])
    }
    @Test func originClassificationFollowsTheTable() throws {
        let rows: [(String, Bool, FaceOrigin)] = [
            (
                "/System/Library/AssetsV2/com_apple_MobileAsset_Font8/x.asset/AssetData/PingFang.ttc", false,
                .systemAsset
            ),
            ("/System/Library/Fonts/Helvetica.ttc", false, .system),
            (
                "/System/Library/PrivateFrameworks/FontServices.framework/Resources/Reserved/PingFangUI.ttc", false,
                .system
            ),
            ("/Library/Fonts/A.ttf", false, .local), ("/elsewhere/A.ttf", true, .activated),
            ("/elsewhere/A.ttf", false, .extraFolder),
        ]
        for (path, registered, expected) in rows {
            #expect(FaceOrigin.classify(path: path, isInsideUserFolder: false, isRegistered: registered) == expected)
        }
        let f = try CatalogFixture(); defer { f.cleanup() }
        _ = try f.stub("A.ttf")
        let alias = f.root.appendingPathComponent("user-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.fonts)
        let result = FontDiscovery(registry: f.registry, configuration: f.configuration).discover(extraFolders: [alias])
        #expect(result.files.first?.origin == .user)
    }
    @Test func catalog9DedupeByFileIdentity() throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let nfc = f.root.appendingPathComponent("ゴシック"),
            nfd = f.root.appendingPathComponent("ゴシック".decomposedStringWithCanonicalMapping)
        let file = try f.stub("A.ttf", in: nfc)
        let alias = f.root.appendingPathComponent("alias"), hard = f.root.appendingPathComponent("hard")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: nfc)
        try FileManager.default.createDirectory(at: hard, withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: file, to: hard.appendingPathComponent("B.ttf"))
        var config = f.configuration; config.standardFolders = [nfc]
        let discovery = FontDiscovery(registry: f.registry, configuration: config)
        let result = discovery.discover(extraFolders: [alias, hard, nfd])
        #expect(result.files.map(\.path) == [file.path])
        _ = try f.stub("C.ttf", in: nfc, bytes: Data(contentsOf: file))
        #expect(discovery.discover(extraFolders: [alias, hard, nfd]).files.count == 2)
    }
    @Test func registeredPathsThatFailDiscoveryAreReported() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let gone = f.root.appendingPathComponent("gone.ttf").path
        let folder = f.root.appendingPathComponent("folder.ttf")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        f.registry.files = [
            .init(path: gone, postscriptNames: ["Gone"]), .init(path: folder.path, postscriptNames: []),
        ]
        let discovered = FontDiscovery(registry: f.registry, configuration: f.configuration).discover(extraFolders: [])
        #expect(
            discovered.issues == [
                .unreadable(path: gone, code: "not_found", message: "File not found."),
                .unreadable(path: folder.path, code: "io_error", message: "Not a regular file."),
            ])
        let snapshot = try await (await f.store()).refresh(.incremental)
        #expect(snapshot.counts.unreadableFiles == 2 && snapshot.counts.files == 0)
    }
    @Test func catalog10UnsupportedFormatsAreCountedNotFailed() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let dfont = try f.stub("A.dfont", bytes: Data("dfont data".utf8)); _ = try f.stub("B.pfb")
        let type1 = try f.stub("extensionless", bytes: Data("%!PS".utf8))
        _ = try f.stub("junk.ttf", bytes: Data("not a font".utf8)); _ = try f.stub("short.ttf", bytes: Data([0, 1]))
        f.registry.files = [.init(path: type1.path, postscriptNames: []), .init(path: dfont.path, postscriptNames: [])]
        let snapshot = try await (await f.store()).refresh(.incremental)
        #expect(snapshot.counts.skippedFiles == 5); #expect(snapshot.counts.unreadableFiles == 0)
        #expect(snapshot.counts.files == 0); #expect(await f.engine.calls.isEmpty)
    }
    @Test func fingerprintOrderIgnoresReorderingCanonicallyEquivalentPaths() {
        let a = "/tmp/Caf\u{e9}.ttf", b = a.decomposedStringWithCanonicalMapping
        func fingerprint(_ paths: [String]) -> String {
            FontDiscovery.computeFingerprint(paths: paths, disabledNames: [], folders: [], stampForPath: { _ in nil })
        }
        #expect(fingerprint([a, b]) == fingerprint([b, a]))
        #expect(fingerprint([a]) != fingerprint([b]))
    }

    @Test func changeFingerprintUsesRegistryBaselineBeforeWalkingRoots() throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("Activated.ttf", in: f.root)
        let trigger = try f.stub("trigger.txt")
        f.registry.files = [.init(path: file.path, postscriptNames: ["Original"])]
        let normal = FontDiscovery(registry: f.registry, configuration: f.configuration)
        let baseline = normal.baseline(extraFolders: [f.fonts]).fingerprint
        let changing = FontDiscovery(registry: f.registry, configuration: f.configuration) { path in
            if path == trigger.path {
                do { try Data([0, 1, 0, 0, 1]).write(to: file, options: .atomic) } catch { Issue.record(error) }
            }
            return FolderWalker.defaultStat(path)
        }
        let captured = changing.baseline(extraFolders: [f.fonts])
        let result = changing.discover(extraFolders: [f.fonts], registrySnapshot: captured.snapshot)
        #expect(captured.fingerprint == baseline)
        #expect(result.files.first?.stamp == DiscoveredFileStamp(file.path))
        #expect(normal.baseline(extraFolders: [f.fonts]).fingerprint != baseline)
    }

    @Test func canonicallyEqualPathsAreProbedBeforeIdentityDeduplication() throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let valid = try f.stub("Valid.ttf")
        let missing = f.root.path + "/Caf\u{e9}.ttf"
        let present = missing.decomposedStringWithCanonicalMapping
        #expect(missing == present && !missing.utf8.elementsEqual(present.utf8))
        f.registry.files = [
            .init(path: missing, postscriptNames: ["Missing"]),
            .init(path: present, postscriptNames: ["Present"]),
        ]
        let discovery = FontDiscovery(registry: f.registry, configuration: f.configuration) { path in
            if path.utf8.elementsEqual(missing.utf8) { return .failed(status: -1, errno: ENOENT) }
            if path.utf8.elementsEqual(present.utf8) { return FolderWalker.defaultStat(valid.path) }
            return FolderWalker.defaultStat(path)
        }
        let result = discovery.discover(extraFolders: [])
        #expect(result.issues.count == 1)
        #expect(result.files.map(\.registeredPostscriptNames) == [["Present"]])
        #expect(result.registryIdentities[missing] == .missing)
        #expect(result.registryIdentities[present]?.identity == DiscoveredFileStamp(valid.path)?.identity)
    }

    @Test func laterNoncollidingAliasCarriesTheOriginalRegistration() throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let nfc = f.root.path + "/Caf\u{e9}.ttf", nfd = nfc.decomposedStringWithCanonicalMapping
        f.registry.files = [
            .init(path: nfc, postscriptNames: ["First"]), .init(path: nfd, postscriptNames: ["Second"]),
        ]
        let discovery = FontDiscovery(registry: f.registry, configuration: f.configuration) { path in
            if path.utf8.elementsEqual(nfc.utf8) { return FolderWalker.defaultStat(a.path) }
            if path.utf8.elementsEqual(nfd.utf8) { return FolderWalker.defaultStat(b.path) }
            return FolderWalker.defaultStat(path)
        }
        let result = discovery.discover(extraFolders: [f.fonts])
        #expect(result.files.first { $0.path == b.path }?.registeredPostscriptNames == ["Second"])
        #expect(result.issues.isEmpty)
    }

    @Test func normalizationCollisionIsReportedBeforeScan() throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let nfc = f.root.path + "/Caf\u{e9}.ttf", nfd = nfc.decomposedStringWithCanonicalMapping
        f.registry.files = [nfc, nfd].map { .init(path: $0, postscriptNames: []) }
        let discovery = FontDiscovery(registry: f.registry, configuration: f.configuration) { path in
            if path.utf8.elementsEqual(nfc.utf8) { return FolderWalker.defaultStat(a.path) }
            if path.utf8.elementsEqual(nfd.utf8) { return FolderWalker.defaultStat(b.path) }
            return FolderWalker.defaultStat(path)
        }
        let result = discovery.discover(extraFolders: [])
        #expect(result.files.map(\.stamp) == [DiscoveredFileStamp(a.path)!])
        #expect(result.issues == [FontDiscovery.discoveryFailure(nfd, status: -1, errno: EEXIST)])
        var cache = CatalogCache(directory: f.cache, readerVersion: 1)
        var file = try #require(result.files.first)
        cache.put(file, faces: [], error: nil)
        #expect(cache.hit(file) != nil)
        file.path = nfd
        #expect(cache.hit(file) == nil)
    }

    @Test func externalTargetsCanDivergeBeforeDeduplication() throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf", in: f.root)
        let b = f.root.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        try FileManager.default.createDirectory(at: f.fonts, withIntermediateDirectories: true)
        for url in [a, b] {
            try FileManager.default.createSymbolicLink(
                at: f.fonts.appendingPathComponent(url.lastPathComponent), withDestinationURL: url)
        }
        let later = f.root.appendingPathComponent("Later")
        let trigger = try f.stub("trigger.txt", in: later)
        let discovery = FontDiscovery(registry: f.registry, configuration: f.configuration) { path in
            if path == trigger.path {
                do { try Data([0, 1, 0, 0, 1]).write(to: b, options: .atomic) } catch { Issue.record(error) }
            }
            return FolderWalker.defaultStat(path)
        }
        let result = discovery.discover(extraFolders: [f.fonts, later])
        #expect(result.files.count == 2)
        #expect(result.files.map(\.stamp) == [a, b].compactMap { DiscoveredFileStamp($0.path) })
    }

    @Test func discoverStatsEachUniqueFontFileAtMostOnceAndPopulatesRegistryIdentities() throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let walkedAndRegistered = try f.stub("Shared.ttf")
        let outside = try f.stub("outside/Activated.ttf", in: f.root)
        let disabled = try f.stub("outside/Disabled.ttf", in: f.root)
        let missingPath = f.root.appendingPathComponent("outside/Missing.ttf").path
        f.registry.files = [
            .init(path: walkedAndRegistered.path, postscriptNames: ["Shared-Regular"]),
            .init(path: outside.path, postscriptNames: ["Activated-Regular"]),
        ]
        f.registry.faces = [
            .init(postscriptName: "Shared-Regular", path: walkedAndRegistered.path, priority: 100, enabled: true),
            .init(postscriptName: "Activated-Regular", path: outside.path, priority: 100, enabled: true),
            .init(postscriptName: "Disabled-Regular", path: disabled.path, priority: 100, enabled: false),
            .init(postscriptName: "Missing-Regular", path: missingPath, priority: 100, enabled: false),
        ]
        let counter = DiscoveryStatCounter()
        let discovery = FontDiscovery(
            registry: f.registry, configuration: f.configuration, statPath: { counter.stat($0) })
        let result = discovery.discover(extraFolders: [f.fonts])
        for path in [walkedAndRegistered.path, outside.path, disabled.path, missingPath] {
            #expect(counter.count(for: path) == 1)
        }
        #expect(result.files.count == 3)
        #expect(
            result.registryIdentities[walkedAndRegistered.path]?.identity
                == DiscoveredFileStamp(walkedAndRegistered.path)?.identity)
        #expect(result.registryIdentities[outside.path]?.identity == DiscoveredFileStamp(outside.path)?.identity)
        #expect(result.registryIdentities[disabled.path]?.identity == DiscoveredFileStamp(disabled.path)?.identity)
        #expect(result.registryIdentities[missingPath] == .missing)
        #expect(!discovery.baseline(extraFolders: [f.fonts]).fingerprint.isEmpty)
    }
}

private final class DiscoveryStatCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func stat(_ path: String) -> PathStatResult {
        lock.withLock { counts[path, default: 0] += 1 }
        return FolderWalker.defaultStat(path)
    }
    func count(for path: String) -> Int { lock.withLock { counts[path] ?? 0 } }
}
