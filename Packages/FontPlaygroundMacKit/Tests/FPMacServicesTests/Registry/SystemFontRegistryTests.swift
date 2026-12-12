import Foundation
import Testing

@testable import FPMacServices

extension InstallationIntegration {
    @Suite(.serialized)
    struct SystemFontRegistryTests {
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
            #expect(Set(snapshot.registeredFontFiles.map(\.path)) == Set(expectedFiles.map(\.path)))
            #expect(Set(snapshot.registeredFaces) == Set(expectedFaces))
            #expect(snapshot.menuVisible == expectedMenu)
            #expect(Set(snapshot.fingerprintPaths) == Set(expectedFingerprint.paths))
            #expect(snapshot.disabledNames.sorted() == expectedFingerprint.disabledNames.sorted())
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
