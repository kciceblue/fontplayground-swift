import Foundation
import Testing

@testable import FPMacServices

extension InstallationIntegration {
    @Suite(.serialized)
    struct SystemFontRegistryTests {
        @Test func snapshotKeepsByteDistinctSpellingsUntilStat() throws {
            let first = try #require(URL(string: "file:///tmp/Caf%C3%A9.ttf#postscript-name=First"))
            let second = try #require(URL(string: "file:///tmp/Cafe%CC%81.ttf#postscript-name=Second"))
            let snapshot = CoreTextFontRegistry().snapshot(
                urls: [first, second, first], descriptors: [], menuVisible: [])
            let fingerprint = CoreTextFontRegistry().fingerprintSnapshot(urls: [first, second, first], descriptors: [])
            #expect(fingerprint.paths.map { Data($0.utf8) } == snapshot.fingerprintPaths.map { Data($0.utf8) })
            #expect(snapshot.registeredFontFiles.map(\.postscriptNames) == [["First"], ["Second"]])
            #expect(
                snapshot.fingerprintPaths.map { Data($0.utf8) } == [
                    Data("/tmp/Caf\u{e9}.ttf".utf8), Data("/tmp/Cafe\u{301}.ttf".utf8),
                ])
        }
        @Test(.enabled(if: TestEnv.appleFonts)) func enumeratesWithoutNameLookups() {
            let registry = CoreTextFontRegistry()
            let start = ContinuousClock.now
            let files = registry.registeredFontFiles()
            let menu = registry.menuVisiblePostScriptNames()
            let faces = registry.registeredFaces(includeDisabled: true)
            let elapsed = start.duration(to: .now)
            #expect(files.contains { $0.path.hasSuffix("/Helvetica.ttc") && $0.postscriptNames.contains("Helvetica") })
            #expect(files.allSatisfy { $0.path.hasPrefix("/") && !$0.path.contains("#") })
            #expect(menu.contains("Helvetica") && !menu.contains("LastResort"))
            #expect(!faces.isEmpty && faces.filter { $0.path != nil }.allSatisfy { $0.priority > 0 })
            print("WP-403 registry three enumerations: \(elapsed)")
            #expect(elapsed < .seconds(0.5))
        }

        @Test func registeredFixturesAreFoundByIdentityIncludingPrivateTmpAlias() throws {
            for privateTmp in [false, true] {
                let directory =
                    privateTmp
                    ? URL(fileURLWithPath: "/private/tmp").appendingPathComponent("fpmac-\(UUID())")
                    : try TestEnv.temporaryDirectory()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let family = "FPRegistry" + TestEnv.tag()
                let url = try FixtureFonts.build([.init(file: "Registry.ttf", family: family)], in: directory)[0]
                let identity = try #require(InstallerFileStat(url.path)?.identity)
                let registry = CoreTextFontRegistry()
                try ProcessScopeFonts.register(url)
                defer { ProcessScopeFonts.unregister(url) }
                #expect(registry.fingerprintSnapshot().paths.contains { InstallerFileStat($0)?.identity == identity })
                let files = registry.registeredFontFiles()
                #expect(
                    files.contains {
                        InstallerFileStat($0.path)?.identity == identity
                            && $0.postscriptNames.contains(family + "-Regular")
                    })
                ProcessScopeFonts.unregister(url)
                #expect(!registry.fingerprintSnapshot().paths.contains { InstallerFileStat($0)?.identity == identity })
                #expect(!registry.registeredFontFiles().contains { InstallerFileStat($0.path)?.identity == identity })
            }
        }

        @Test(.enabled(if: TestEnv.appleFonts)) func singlePassSnapshotMatchesIndividualQueries() {
            let counts = RegistryHookCounter()
            let registry = CoreTextFontRegistry(hooks: counts.hooks)
            let snapshot = registry.snapshot()
            #expect(counts.availableFontURLs == 1)
            #expect(counts.availableCollections == [true])
            #expect(counts.availablePostScriptNames == 1)

            let expectedFiles = registry.registeredFontFiles()
            let expectedFaces = registry.registeredFaces(includeDisabled: true)
            let expectedMenu = registry.menuVisiblePostScriptNames()
            let expectedFingerprint = registry.fingerprintSnapshot()
            // Other tests register temporary fonts at process scope between these CoreText calls.
            func system(_ path: String) -> Bool { path.hasPrefix("/System/Library/Fonts/") }
            let paths = Set(expectedFiles.map(\.path).filter(system))
            let faces = Set(expectedFaces.filter { $0.path.map(system) == true })
            let names = Set(faces.map(\.postscriptName))
            #expect(!paths.isEmpty && !names.isEmpty)
            #expect(Set(snapshot.registeredFontFiles.map(\.path).filter(system)) == paths)
            #expect(Set(snapshot.registeredFaces.filter { $0.path.map(system) == true }) == faces)
            #expect(snapshot.menuVisible.intersection(names) == expectedMenu.intersection(names))
            #expect(Set(snapshot.fingerprintPaths.filter(system)) == Set(expectedFingerprint.paths.filter(system)))
            #expect(
                Set(snapshot.disabledNames).intersection(names)
                    == Set(expectedFingerprint.disabledNames).intersection(names))
        }
    }
}

private final class RegistryHookCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _availableFontURLs = 0
    private var _availableCollections: [Bool] = []
    private var _availablePostScriptNames = 0
    var availableFontURLs: Int { lock.withLock { _availableFontURLs } }
    var availableCollections: [Bool] { lock.withLock { _availableCollections } }
    var availablePostScriptNames: Int { lock.withLock { _availablePostScriptNames } }
    var hooks: CoreTextFontRegistry.Hooks {
        CoreTextFontRegistry.Hooks(
            onCopyAvailableFontURLs: { [self] in lock.withLock { _availableFontURLs += 1 } },
            onCreateAvailableCollection: { [self] includeDisabled in
                lock.withLock { _availableCollections.append(includeDisabled) }
            },
            onCopyAvailablePostScriptNames: { [self] in lock.withLock { _availablePostScriptNames += 1 } })
    }
}
