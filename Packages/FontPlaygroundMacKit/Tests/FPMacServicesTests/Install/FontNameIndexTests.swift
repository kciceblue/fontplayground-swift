import Foundation
import Testing
import os

@testable import FPMacServices

extension InstallationIntegration {
    struct FontNameIndexTests {
        private struct DisabledRegistry: SystemFontRegistry {
            let face: RegisteredFaceInfo
            func registeredFontFiles() -> [RegisteredFontFile] { [] }
            func menuVisiblePostScriptNames() -> Set<String> { [] }
            func registeredFaces(includeDisabled: Bool) -> [RegisteredFaceInfo] { includeDisabled ? [face] : [] }
        }

        @Test(.enabled(if: TestEnv.appleFonts))
        func install3Install4Tooling7SystemNamesAreFoundWithoutNameMatching() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let registry = InstallTestRegistry()
            let entries = try SystemFontNameSource(
                registry: registry, folders: [(URL(fileURLWithPath: "/System/Library/Fonts"), .system)],
                userFontsFolder: f.fonts
            ).nameEntries()
            for family in ["Helvetica", "hELVETICA", "Times"] {
                #expect(
                    entries.contains {
                        $0.domain == .system && $0.familyKeys.contains(SystemFontNameSource.fold(family))
                    })
            }
            #expect(entries.contains { $0.domain == .system && $0.postscriptName == "Helvetica-Bold" })
            #expect(entries.contains { $0.domain == .system && $0.fullNameKeys.contains("helvetica bold") })
            let menu = registry.menuVisiblePostScriptNames()
            for (ps, family) in [("PingFangSC-Regular", "苹方-简"), ("STSongti-SC-Regular", "宋体-简")] {
                if menu.contains(ps) {
                    #expect(
                        entries.contains {
                            $0.domain == .system && $0.familyKeys.contains(SystemFontNameSource.fold(family))
                        })
                } else {
                    print("WP-403 localized system assertion skipped: \(ps) is not installed")
                }
            }
        }

        @Test func disabledFaceWithNoPathRetainsItsFamilyAndBlocks() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let registry = DisabledRegistry(
                face: .init(
                    postscriptName: "Disabled-Regular", path: nil,
                    priority: 1000, enabled: false, familyName: " Disabled Family "))
            let entries = try SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts)
                .nameEntries()
            let entry = try #require(entries.first)
            #expect(entries.count == 1 && entry.path == nil && entry.domain == .other)
            #expect(entry.familyKeys == ["disabled family"] && entry.postscriptName == "Disabled-Regular")
            let query = InstallQuery(family: "DISABLED FAMILY", style: "Regular", postscriptName: "New-Regular")
            #expect(
                ConflictChecker.decide(query: query, entries: entries, ours: { _ in nil }, fileExists: { _ in false })
                    == .block(.youHave(name: "DISABLED FAMILY")))
        }

        @Test func disabledFileAndFolderAliasesAreIndexedOnce() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let source = try f.source()
            let alias = f.root.appendingPathComponent("Alias")
            try FileManager.default.createSymbolicLink(
                at: alias, withDestinationURL: source.deletingLastPathComponent())
            let registry = DisabledRegistry(
                face: .init(
                    postscriptName: f.query.postscriptName, path: source.path,
                    priority: 1000, enabled: false, familyName: f.family))
            let entries = try SystemFontNameSource(
                registry: registry, folders: [(alias, .local)], userFontsFolder: f.fonts
            )
            .nameEntries()
            let hits = entries.filter { $0.postscriptName == f.query.postscriptName }
            #expect(hits.count == 1 && hits.first?.domain == .local)
            #expect(SystemFontNameSource.fold("  CAFÉ\n") == SystemFontNameSource.fold("cafe\u{301}"))
        }

        @Test func indexRebuildsAfterFolderChange() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let index = FontNameIndex(source: .init(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts))
            #expect(try index.entries().isEmpty)
            try FileManager.default.copyItem(at: f.source(), to: f.fonts.appendingPathComponent("new.ttf"))
            #expect(try index.entries().contains { $0.postscriptName == f.query.postscriptName })
            index.invalidate()
            #expect(try index.entries().contains { $0.postscriptName == f.query.postscriptName })
        }

        @Test func incrementalRebuildReparsesOnlyChangedFiles() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let systemFolder = f.root.appendingPathComponent("SystemFonts")
            try FileManager.default.createDirectory(at: systemFolder, withIntermediateDirectories: true)

            let sysAQuery = InstallQuery(family: "Sys A " + TestEnv.tag(), style: "Regular", postscriptName: "SysA-Reg")
            let sysBQuery = InstallQuery(family: "Sys B " + TestEnv.tag(), style: "Regular", postscriptName: "SysB-Reg")
            let user1Query = InstallQuery(
                family: "User One " + TestEnv.tag(), style: "Regular", postscriptName: "UserOne-Reg")
            let user2Query = InstallQuery(
                family: "User Two " + TestEnv.tag(), style: "Regular", postscriptName: "UserTwo-Reg")
            let user1UpdatedQuery = InstallQuery(
                family: "User One V2 " + TestEnv.tag(), style: "Regular", postscriptName: "UserOneV2-Reg")

            let sysAURL = systemFolder.appendingPathComponent("sys-a.ttf")
            let sysBURL = systemFolder.appendingPathComponent("sys-b.ttf")
            let user1URL = f.fonts.appendingPathComponent("user-1.ttf")
            let user2URL = f.fonts.appendingPathComponent("user-2.ttf")
            try FileManager.default.copyItem(at: f.source(query: sysAQuery, file: "a.ttf"), to: sysAURL)
            try FileManager.default.copyItem(at: f.source(query: sysBQuery, file: "b.ttf"), to: sysBURL)
            try FileManager.default.copyItem(at: f.source(query: user1Query, file: "u1.ttf"), to: user1URL)

            let parsedPaths = OSAllocatedUnfairLock(initialState: [String]())
            let source = SystemFontNameSource(
                registry: EmptyRegistry(), folders: [(systemFolder, .system)], userFontsFolder: f.fonts
            ) { url, domain in
                parsedPaths.withLock { $0.append(url.lastPathComponent) }
                return SystemFontNameSource.extractEntries(at: url, domain: domain)
            }
            let index = FontNameIndex(source: source)

            let coldEntries = try index.entries()
            #expect(Set(coldEntries.map(\.postscriptName)) == ["SysA-Reg", "SysB-Reg", "UserOne-Reg"])
            #expect(Set(parsedPaths.withLock { $0 }) == ["sys-a.ttf", "sys-b.ttf", "user-1.ttf"])

            parsedPaths.withLock { $0.removeAll() }
            _ = try index.entries()
            #expect(parsedPaths.withLock { $0 }.isEmpty)

            // Adding a new file in the user font folder re-parses only the added file.
            try FileManager.default.copyItem(at: f.source(query: user2Query, file: "u2.ttf"), to: user2URL)
            let afterAdd = try index.entries()
            #expect(Set(afterAdd.map(\.postscriptName)) == ["SysA-Reg", "SysB-Reg", "UserOne-Reg", "UserTwo-Reg"])
            #expect(parsedPaths.withLock { $0 } == ["user-2.ttf"])

            // Modifying one file and invalidating re-parses only the modified file.
            parsedPaths.withLock { $0.removeAll() }
            let replacement = try f.source(query: user1UpdatedQuery, chars: "abcdef", file: "u1-v2.ttf")
            let updatedBytes = try Data(contentsOf: replacement)
            try updatedBytes.write(to: user1URL, options: .atomic)
            index.invalidate()
            let afterModify = try index.entries()
            #expect(
                Set(afterModify.map(\.postscriptName)) == ["SysA-Reg", "SysB-Reg", "UserOneV2-Reg", "UserTwo-Reg"])
            #expect(parsedPaths.withLock { $0 } == ["user-1.ttf"])
        }

        @Test func unstableSecondReadCannotAuthorizeAnInstall() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            try FileManager.default.copyItem(at: f.source(), to: f.fonts.appendingPathComponent("test.ttf"))
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                url, _ in
                do { try Data("replacement".utf8).write(to: url, options: .atomic) } catch { Issue.record(error) }
                return ([], false)
            }
            #expect(throws: InstallError.self) { try FontNameIndex(source: source).entries() }
            let supplemental: any FontNameSource = source
            #expect(throws: InstallError.self) { try supplemental.nameEntries() }
        }

        @Test func disabledRegistrationLocationAndPathlessFamilyInvalidateTheIndex() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = try f.source()
            let registry = FakeRegistry()
            var face = RegisteredFaceInfo(
                postscriptName: f.query.postscriptName, path: nil, priority: 1, enabled: false, familyName: "First")
            registry.faces = [face]
            let index = FontNameIndex(source: .init(registry: registry, folders: [], userFontsFolder: f.fonts))
            #expect(try index.entries().first?.familyKeys == ["first"])
            face.familyName = "Second"
            registry.faces = [face]
            #expect(try index.entries().first?.familyKeys == ["second"])
            face.path = file.path
            registry.faces = [face]
            #expect(try index.entries().first?.path == file.path)
        }

        @Test func folderOnlyFileChangedDuringFingerprintIsRetriedBeforePublication() throws {
            struct ChangingRegistry: SystemFontRegistry {
                let path: String
                let reads = OSAllocatedUnfairLock(initialState: 0)
                func registeredFontFiles() -> [RegisteredFontFile] {
                    let read = reads.withLock {
                        $0 += 1; return $0
                    }
                    if read == 2 {
                        do {
                            try FileManager.default.setAttributes(
                                [.modificationDate: Date(timeIntervalSince1970: 50)], ofItemAtPath: path)
                        } catch { Issue.record(error) }
                    }
                    return []
                }
                func registeredFaces(includeDisabled: Bool) -> [RegisteredFaceInfo] { [] }
                func menuVisiblePostScriptNames() -> Set<String> { [] }
            }
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = f.fonts.appendingPathComponent("folder.ttf")
            try FileManager.default.copyItem(at: f.source(), to: file)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let source = SystemFontNameSource(
                registry: ChangingRegistry(path: file.path), folders: [], userFontsFolder: f.fonts
            ) { url, domain in
                var read = SystemFontNameSource.extractEntries(at: url, domain: domain)
                if calls.withLock({
                    $0 += 1; return $0 == 1
                }) {
                    for i in read.entries.indices { read.entries[i].postscriptName = "Stale" }
                }
                return read
            }
            #expect(try source.nameEntries().map(\.postscriptName) == [f.query.postscriptName])
            #expect(calls.withLock { $0 } == 2)
        }

        @Test func missingDisabledPathReturningOutsideRootsInvalidatesWarmIndex() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = try f.source()
            let moved = file.deletingLastPathComponent().appendingPathComponent("moved")
            let registry = DisabledRegistry(
                face: .init(
                    postscriptName: f.query.postscriptName, path: file.path, priority: 1, enabled: false))
            let index = FontNameIndex(source: .init(registry: registry, folders: [], userFontsFolder: f.fonts))
            #expect(try index.entries().first?.postscriptName == f.query.postscriptName)
            try FileManager.default.moveItem(at: file, to: moved)
            #expect(try index.entries().isEmpty)
            try FileManager.default.moveItem(at: moved, to: file)
            #expect(try index.entries().first?.postscriptName == f.query.postscriptName)
        }

        @Test(arguments: [false, true]) func incompletePostScriptDescriptorsReportTheFile(emptyName: Bool) throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = try f.source()
            let registry = FakeRegistry()
            registry.files = [.init(path: file.path, postscriptNames: [f.query.postscriptName])]
            if !emptyName {
                registry.faces = [.init(postscriptName: "Second", path: file.path, priority: 1, enabled: false)]
            }
            let reads = OSAllocatedUnfairLock(initialState: 0)
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts) {
                url, domain in
                reads.withLock { $0 += 1 }
                var read = SystemFontNameSource.extractEntries(at: url, domain: domain)
                if emptyName {
                    for i in read.entries.indices { read.entries[i].postscriptName = "" }
                }
                return read
            }
            do {
                _ = try source.nameEntries()
                Issue.record("An incomplete registration was accepted")
            } catch InstallError.fileSystem(let operation, let message) {
                #expect(operation == "read")
                #expect(message.contains(file.lastPathComponent))
            }
            #expect(reads.withLock { $0 } == 2)
        }

        @Test(arguments: [false, true])
        func enabledRegistrationChangeForUnmodifiedFileCannotUsePartialIndex(duringBuild: Bool) throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = try f.source()
            let registry = FakeRegistry()
            let expanded = RegisteredFontFile(path: file.path, postscriptNames: [f.query.postscriptName, "Another"])
            registry.files = [.init(path: file.path, postscriptNames: [f.query.postscriptName])]
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts) {
                url, domain in
                if duringBuild { registry.files = [expanded] }
                return SystemFontNameSource.extractEntries(at: url, domain: domain)
            }
            let index = FontNameIndex(source: source)
            if !duringBuild {
                #expect(try index.entries().count == 1)
                registry.files = [expanded]
            }
            #expect(throws: InstallError.self) { try index.entries() }
        }

        @Test func supplementalReadFailureIncludesPathAndSystemError() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = f.fonts.appendingPathComponent("locked.ttf")
            let other = try f.source(file: file.lastPathComponent)
            try FileManager.default.copyItem(at: other, to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
            let source = SystemFontNameSource(
                registry: EmptyRegistry(), folders: [(other.deletingLastPathComponent(), .local)],
                userFontsFolder: f.fonts
            ) { url, domain in
                if domain == .local { return SystemFontNameSource.extractEntries(at: url, domain: domain) }
                return ([], false)
            }
            do {
                _ = try source.nameEntries()
                Issue.record("Unreadable font did not fail")
            } catch InstallError.fileSystem(let operation, let message) {
                #expect(operation == "read")
                #expect(message.contains(file.path) && !message.contains(other.path))
                #expect(message.contains(String(cString: strerror(EACCES))))
            }
        }

        @Test func inaccessibleSubfolderCannotPublishAnEmptyIndexAndRecovers() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let folder = f.fonts.appendingPathComponent("Nested")
            let optionalRoot = f.root.appendingPathComponent("Absent")
            let manager = FileManager.default
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try manager.copyItem(at: f.source(), to: folder.appendingPathComponent("A.ttf"))
            let index = FontNameIndex(
                source: .init(registry: EmptyRegistry(), folders: [(optionalRoot, .local)], userFontsFolder: f.fonts))
            #expect(try index.entries().map(\.postscriptName) == [f.query.postscriptName])
            try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
            defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            do {
                _ = try index.entries()
                Issue.record("An unreadable folder was treated as empty")
            } catch InstallError.fileSystem(let operation, let message) {
                #expect(operation == "read")
                #expect(message.contains(folder.lastPathComponent))
            }
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            #expect(try index.entries().map(\.postscriptName) == [f.query.postscriptName])
        }

        @Test func fileAddedToExistingSubfolderInvalidatesWarmIndex() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let folder = f.fonts.appendingPathComponent("Subfolder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let index = FontNameIndex(source: .init(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts))
            #expect(try index.entries().isEmpty)
            try FileManager.default.copyItem(at: f.source(), to: folder.appendingPathComponent("new.ttf"))
            #expect(try index.entries().map(\.postscriptName) == [f.query.postscriptName])
        }

        @Test(arguments: [false, true]) func namelessRegisteredFilesStillRequireSuccessfulReads(enabled: Bool) throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = f.root.appendingPathComponent("nameless")
            try Data("unknown".utf8).write(to: file, options: .atomic)
            let registry = FakeRegistry()
            registry.faces = [.init(postscriptName: "", path: file.path, priority: 1, enabled: enabled)]
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts) { _, _ in
                ([], false)
            }
            #expect(throws: InstallError.self) { try source.nameEntries() }
        }

        @Test func changingRegistrationDuringIncompleteRetryUsesTransientError() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = try f.source()
            let registry = FakeRegistry()
            registry.files = [.init(path: file.path, postscriptNames: ["One"])]
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts) {
                url, domain in
                let next = registry.files.first?.postscriptNames == ["One"] ? "Two" : "Three"
                registry.files = [.init(path: file.path, postscriptNames: [next])]
                return SystemFontNameSource.extractEntries(at: url, domain: domain)
            }
            #expect(throws: InstallError.fileSystem(operation: "read", message: String(cString: strerror(EAGAIN)))) {
                try source.nameEntries()
            }
        }

        @Test func failedRetryCannotResurrectThePreviousWarmIndex() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = f.fonts.appendingPathComponent("folder-only.ttf")
            try FileManager.default.copyItem(at: f.source(), to: file)
            let transient = f.root.appendingPathComponent("transient.ttf")
            try Data("bad registration".utf8).write(to: transient, options: .atomic)
            let registry = FakeRegistry()
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let index = FontNameIndex(
                source: .init(registry: registry, folders: [], userFontsFolder: f.fonts) {
                    url, domain in
                    if url.path == transient.path { return ([], false) }
                    calls.withLock { $0 += 1 }
                    return SystemFontNameSource.extractEntries(at: url, domain: domain)
                })
            #expect(try index.entries().count == 1)
            registry.files = [.init(path: transient.path, postscriptNames: ["Temporary"])]
            #expect(throws: InstallError.self) { try index.entries() }
            registry.files = []
            let before = calls.withLock { $0 }
            #expect(try index.entries().map(\.postscriptName) == [f.query.postscriptName])
            #expect(calls.withLock { $0 } == before + 1)
        }

        @Test func fontSuffixDirectoryIsTraversedButNeverParsed() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let directory = f.fonts.appendingPathComponent("folder.otf")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: f.source(), to: directory.appendingPathComponent("font.ttf"))
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                url, domain in
                #expect(url.lastPathComponent == "font.ttf")
                return SystemFontNameSource.extractEntries(at: url, domain: domain)
            }
            #expect(try source.nameEntries().map(\.postscriptName) == [f.query.postscriptName])
        }

        @Test func disabledFaceWithoutRecognizedSignatureStillNeedsDescriptors() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = f.root.appendingPathComponent("disabled")
            try Data("unrecognized".utf8).write(to: file, options: .atomic)
            let registry = DisabledRegistry(
                face: .init(
                    postscriptName: "Disabled", path: file.path, priority: 1, enabled: false))
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts) { _, _ in
                calls.withLock { $0 += 1 }
                return ([], false)
            }
            #expect(throws: InstallError.self) { try source.nameEntries() }
            #expect(calls.withLock { $0 } == 2)
        }

        @Test func preservedModificationTimeDoesNotHideInPlaceChanges() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let url = f.fonts.appendingPathComponent("test.ttf")
            try FileManager.default.copyItem(at: f.source(), to: url)
            let old = Date(timeIntervalSince1970: 1_600_000_000)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            let initial = try #require(InstallerFileStat(url.path))
            let count = OSAllocatedUnfairLock(initialState: 0)
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                file, domain in
                count.withLock { $0 += 1 }
                return SystemFontNameSource.extractEntries(at: file, domain: domain)
            }
            let index = FontNameIndex(source: source)
            _ = try index.entries()
            let data = try Data(contentsOf: url)
            try data.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            let current = try #require(InstallerFileStat(url.path))
            #expect(initial.identity == current.identity && initial.size == current.size)
            #expect(
                initial.modifiedSeconds == current.modifiedSeconds && initial.modifiedNanos == current.modifiedNanos)
            // No install notification or change to the parent directory.
            _ = try index.entries()
            #expect(count.withLock { $0 } == 2)
        }

        @Test func failedReadIsRetriedBeforePublishingEvenWithUnchangedStamp() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            try FileManager.default.copyItem(at: f.source(), to: f.fonts.appendingPathComponent("test.ttf"))
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                url, domain in
                let attempt = calls.withLock {
                    $0 += 1; return $0
                }
                return attempt == 1 ? ([], false) : SystemFontNameSource.extractEntries(at: url, domain: domain)
            }
            let index = FontNameIndex(source: source)
            #expect(try index.entries().map(\.postscriptName) == [f.query.postscriptName])
            index.invalidate()
            #expect(try index.entries().map(\.postscriptName) == [f.query.postscriptName])
            #expect(calls.withLock { $0 } == 2)
        }

        @Test func descriptorOnlyReadDoesNotHideLocalizedNamesOnRebuild() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            try FileManager.default.copyItem(at: f.source(), to: f.fonts.appendingPathComponent("test.ttf"))
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                url, domain in
                let first = calls.withLock {
                    $0 += 1; return $0 == 1
                }
                var read = SystemFontNameSource.extractEntries(at: url, domain: domain)
                if first {
                    read.complete = false
                } else {
                    for i in read.entries.indices { read.entries[i].familyKeys.insert("localized") }
                }
                return read
            }
            let index = FontNameIndex(source: source)
            let first = try #require(try index.entries().first)
            #expect(first.familyKeys.contains("localized"))
            index.invalidate()
            let recovered = try #require(try index.entries().first)
            #expect(recovered.familyKeys.contains("localized"))
            #expect(calls.withLock { $0 } == 2)
        }

        @Test(arguments: [false, true])
        func partialCollectionDescriptorsNeverAuthorizeAnInstall(expanded: Bool) throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let family = "Collection" + TestEnv.tag()
            _ = try FixtureFonts.build(
                [
                    FontSpec(
                        file: "Test.ttc", family: family,
                        faces: [
                            .init(file: "Regular.ttf", family: family),
                            .init(file: "Bold.ttf", family: family, style: "Bold", weightClass: 700),
                        ])
                ], in: f.fonts)
            let complete = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts)
            #expect(try complete.nameEntries().count == 2)
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                url, domain in
                let entries = SystemFontNameSource.extractEntries(at: url, domain: domain).entries
                var first = Array(entries.prefix(1))
                if expanded, var instance = first.first, let other = entries.last {
                    instance.postscriptName = other.postscriptName
                    // The name is shared, but the instance still has the first
                    // face's underlying name table.
                    #expect(instance.sourceNameTable != other.sourceNameTable)
                    first.append(instance)
                }
                return (first, true)
            }
            let partial = source.buildSnapshot(reusing: [:])
            #expect(!partial.stable && partial.fileCache.isEmpty)
            #expect(throws: InstallError.self) { try source.nameEntries() }
        }

        @Test func duplicateDescriptorsCannotReplaceADifferentLocalizedTable() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let tag = TestEnv.tag(), shared = "Shared" + tag
            _ = try FixtureFonts.build(
                [
                    FontSpec(
                        file: "Shared.ttc", family: shared,
                        faces: [
                            .init(
                                file: "First.ttf", family: shared, postscriptName: shared,
                                localizedFamily: ["0x0804": "甲\(tag)"]),
                            .init(
                                file: "Second.ttf", family: shared, postscriptName: shared,
                                localizedFamily: ["0x0804": "乙\(tag)"]),
                        ])
                ], in: f.fonts)
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                url, domain in
                let read = SystemFontNameSource.extractEntries(at: url, domain: domain)
                guard let first = read.entries.first else {
                    Issue.record("Expected a descriptor from the first collection member")
                    return ([], false)
                }
                #expect(first.postscriptName == shared)
                return ([first, first], true)
            }
            let partial = source.buildSnapshot(reusing: [:])
            #expect(!partial.stable && partial.fileCache.isEmpty)
            #expect(throws: InstallError.self) { try source.nameEntries() }
        }

        @Test func standaloneStaticDescriptorMustMatchTheObservedFile() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let original = try f.source()
            let other = try f.source(
                query: .init(family: "Alternate", style: "Regular", postscriptName: f.query.postscriptName),
                file: "other.ttf")
            let registry = FakeRegistry()
            registry.files = [.init(path: original.path, postscriptNames: [f.query.postscriptName])]
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts) {
                _, domain in SystemFontNameSource.extractEntries(at: other, domain: domain)
            }
            let result = source.buildSnapshot(reusing: [:])
            #expect(!result.stable && result.fileCache.isEmpty)
            #expect(throws: InstallError.self) { try source.nameEntries() }
        }

        @Test func standaloneNamedInstanceCannotHideAnOmittedBaseFace() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let name = "Variable" + TestEnv.tag()
            _ = try FixtureFonts.build(
                [
                    FontSpec(
                        file: "Variable.ttf", family: name, postscriptName: name + "-Regular",
                        axes: [.init(tag: "wght", min: 100, default: 400, max: 900)])
                ], in: f.fonts)
            let complete = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts)
            #expect(try complete.nameEntries().contains { $0.postscriptName == name + "-Regular" })
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                url, domain in
                var read = SystemFontNameSource.extractEntries(at: url, domain: domain)
                for i in read.entries.indices { read.entries[i].postscriptName = name + "-Bold" }
                return read
            }
            #expect(throws: InstallError.self) { try source.nameEntries() }
        }

        @Test func metadataValidationDistinguishesStatFailuresFromChanges() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let stamp = try #require(InstallerFileStat(f.fonts.path))
            #expect(InstallerPathState.present(stamp).validationError(for: stamp) == nil)
            #expect(InstallerPathState(f.root.path).validationError(for: stamp) == EAGAIN)
            for code in [EACCES, EIO, ENOENT] {
                #expect(InstallerPathState.unavailable(code).validationError(for: stamp) == code)
            }
        }

        @Test func completeRegisteredSuitcaseCanHaveAnEmptyDataFork() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = f.root.appendingPathComponent("Resource.dfont")
            try Data().write(to: file, options: .atomic)
            let registry = FakeRegistry()
            registry.files = [.init(path: file.path, postscriptNames: [f.query.postscriptName])]
            // Model the complete metadata CoreText supplies from the resource fork.
            let metadata = SystemFontNameSource.extractEntries(at: try f.source(), domain: .other)
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts) {
                _, _ in metadata
            }
            #expect(try source.nameEntries().map(\.postscriptName) == [f.query.postscriptName])
        }

        @Test func headerReadFailureKeepsTheOriginalFileError() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = f.fonts.appendingPathComponent("Locked.ttf")
            try FileManager.default.copyItem(at: f.source(), to: file)
            let cached = SystemFontNameSource.extractEntries(at: file, domain: .user)
            #expect(cached.complete)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                _, _ in cached
            }
            let result = source.buildSnapshot(reusing: [:])
            guard case .fileSystem(let operation, let message) = result.readFailure else {
                Issue.record("Missing collection header I/O error")
                return
            }
            #expect(operation == "read" && message.contains(String(cString: strerror(EACCES))))
            #expect(result.fileCache.isEmpty && !result.stable)
        }

        @Test func incompleteFontReadsCannotAuthorizeAnInstall() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            try FileManager.default.copyItem(at: f.source(), to: f.fonts.appendingPathComponent("test.ttf"))
            for descriptorOnly in [false, true] {
                let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                    url, domain in
                    let entries = SystemFontNameSource.extractEntries(at: url, domain: domain).entries
                    return (descriptorOnly ? entries : [], false)
                }
                #expect(throws: InstallError.self) { try source.nameEntries() }
            }
        }

        @Test(arguments: [false, true])
        func missingThenInaccessiblePathCannotValidateAnEmptyIndex(registered: Bool) throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let parent = f.root.appendingPathComponent("External")
            let url = parent.appendingPathComponent("Blocked.ttf")
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            let registry = FakeRegistry()
            if registered {
                registry.files = [.init(path: url.path, postscriptNames: [f.query.postscriptName])]
            } else {
                registry.faces = [
                    .init(postscriptName: f.query.postscriptName, path: url.path, priority: 1, enabled: false)
                ]
            }
            let index = FontNameIndex(source: .init(registry: registry, folders: [], userFontsFolder: f.fonts))
            #expect(try index.entries().isEmpty)
            try FileManager.default.copyItem(at: f.source(), to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: parent.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
            #expect(throws: InstallError.self) { try index.entries() }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            #expect(try index.entries().map(\.postscriptName) == [f.query.postscriptName])
        }

        @Test func registryAliasOrderChangesTheWinningDomainWithoutReparsing() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let local = try f.source()
            let user = f.fonts.appendingPathComponent("User.ttf")
            try FileManager.default.linkItem(at: local, to: user)
            let registry = FakeRegistry()
            registry.files = [user, local].map { .init(path: $0.path, postscriptNames: [f.query.postscriptName]) }
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let source = SystemFontNameSource(
                registry: registry, folders: [(local.deletingLastPathComponent(), .local)], userFontsFolder: f.fonts
            ) { url, domain in
                calls.withLock { $0 += 1 }
                return SystemFontNameSource.extractEntries(at: url, domain: domain)
            }
            let index = FontNameIndex(source: source)
            #expect(try index.entries().first?.domain == .user)
            registry.files.reverse()
            let entry = try #require(try index.entries().first)
            #expect(entry.domain == .local && entry.path == local.path)
            #expect(calls.withLock { $0 } == 1)
        }

        @Test func formatProbeRejectsReplacementsBeforeReading() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let original = try f.source()
            let stamp = try #require(InstallerFileStat(original.path))
            let replacement = f.root.appendingPathComponent("Replacement.ttf")
            try Data("abc".utf8).write(to: replacement, options: .atomic)
            let result = FontDiscovery.probeFormat(replacement.path) { InstallerFileStat($0) == stamp }
            #expect(result == .unreadable(errno: EAGAIN))
            let pipe = f.root.appendingPathComponent("Pipe.ttf")
            try #require(mkfifo(pipe.path, 0o600) == 0)
            #expect(FontDiscovery.probeFormat(pipe.path) == .unreadable(errno: EAGAIN))
        }

        @Test func replacingTheParseDestinationWithJunkCannotValidateAnIncompleteFont() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let original = try f.source(), alias = f.fonts.appendingPathComponent("Linked.ttf")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                url, _ in
                do {
                    try Data("not a font".utf8).write(to: url, options: .atomic)
                } catch { Issue.record(error) }
                return ([], false)
            }
            let result = source.buildSnapshot(reusing: [:])
            #expect(!result.stable && result.fileCache.isEmpty)
        }

        @Test func temporaryRedirectDuringParsingCannotPoisonRegisteredNames() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let original = try f.source()
            let other = try f.source(
                query: .init(family: "Alternate", style: "Regular", postscriptName: f.query.postscriptName),
                file: "other.ttf")
            let alias = f.root.appendingPathComponent("Registered.ttf")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
            let registry = FakeRegistry()
            registry.files = [.init(path: alias.path, postscriptNames: [f.query.postscriptName])]
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts) {
                url, domain in
                do {
                    try FileManager.default.removeItem(at: alias)
                    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other)
                    let result = SystemFontNameSource.extractEntries(at: url, domain: domain)
                    try FileManager.default.removeItem(at: alias)
                    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
                    return result
                } catch {
                    Issue.record(error)
                    return ([], false)
                }
            }
            let index = FontNameIndex(source: source)
            for _ in 0..<2 {
                let entry = try #require(try index.entries().first)
                #expect(entry.path == alias.path)
                #expect(entry.familyKeys.contains(SystemFontNameSource.fold(f.family)))
                #expect(!entry.familyKeys.contains("alternate"))
                index.invalidate()
            }
        }

        @Test func cacheReuseRestoresExactUnicodePathSpelling() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = try f.source(file: "Café.ttf")
            let registry = FakeRegistry()
            registry.files = [.init(path: file.path, postscriptNames: [f.query.postscriptName])]
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts)
            let snapshot = source.buildSnapshot(reusing: [:])
            let cached = try #require(snapshot.fileCache.values.first)
            let prior =
                cached.path.utf8.elementsEqual(cached.path.precomposedStringWithCanonicalMapping.utf8)
                ? cached.path.decomposedStringWithCanonicalMapping : cached.path.precomposedStringWithCanonicalMapping
            #expect(prior == cached.path && !prior.utf8.elementsEqual(cached.path.utf8))
            var entries = cached.entries
            for index in entries.indices { entries[index].path = prior }
            let reused = source.buildSnapshot(reusing: [
                cached.stat.identity: .init(stat: cached.stat, path: prior, domain: cached.domain, entries: entries)
            ])
            let path = try #require(reused.entries.first?.path)
            #expect(path.utf8.elementsEqual(file.path.utf8))
        }

        @Test func failedNestedDirectoryStampCannotValidateALinkedRoot() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let manager = FileManager.default
            let nested = String(repeating: "n", count: 160)
            try manager.createDirectory(at: f.fonts.appendingPathComponent(nested), withIntermediateDirectories: true)
            // The physical path can be enumerated while the configured path is too long to stat.
            var parent = f.root
            while parent.path.utf8.count < Int(MAXPATHLEN) - 300 {
                parent = parent.appendingPathComponent(String(repeating: "a", count: 140), isDirectory: true)
            }
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            let alias = String(repeating: "b", count: Int(MAXPATHLEN) - parent.path.utf8.count - 100)
            let link = parent.appendingPathComponent(alias, isDirectory: true)
            try manager.createSymbolicLink(at: link, withDestinationURL: f.fonts)
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: link)
            let result = source.buildSnapshot(reusing: [:])
            #expect(!result.stable)
            guard case .fileSystem(let operation, let message) = result.readFailure else {
                Issue.record("Expected a nested directory error")
                return
            }
            #expect(
                operation == "read" && message.contains(nested)
                    && message.contains(String(cString: strerror(ENAMETOOLONG))))
            #expect(throws: InstallError.self) { try source.nameEntries() }
        }

        @Test func linkedLocalRootPreservesItsConfiguredAncestorsAndNestedPaths() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let physical = f.fonts.appendingPathComponent("External")
            let nested = physical.appendingPathComponent("Subfolder")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            let link = f.root.appendingPathComponent("LocalFonts")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: physical)
            try FileManager.default.copyItem(at: f.source(), to: nested.appendingPathComponent("Font.ttf"))
            let expected = link.appendingPathComponent("Subfolder/Font.ttf")
            let index = FontNameIndex(
                source: .init(
                    registry: EmptyRegistry(), folders: [(link, .local)], userFontsFolder: f.fonts))
            for _ in 0..<2 {
                let entries = try index.entries()
                #expect(entries.count == 1)
                #expect(entries.first?.domain == .local)
                #expect(entries.first?.path == expected.path)
                index.invalidate()
            }
        }

        @Test func folderBelowLinkedAncestorWalksTheCapturedDestination() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let current = f.root.appendingPathComponent("Current")
            let first = f.root.appendingPathComponent("First")
            let second = f.root.appendingPathComponent("Second")
            for tree in [first, second] {
                try FileManager.default.createDirectory(
                    at: tree.appendingPathComponent("Fonts"), withIntermediateDirectories: true)
            }
            let file = first.appendingPathComponent("Fonts/A.ttf")
            try FileManager.default.copyItem(at: f.source(), to: file)
            try FileManager.default.createSymbolicLink(at: current, withDestinationURL: first)
            let folder = current.appendingPathComponent("Fonts")
            let original = InstallerPathState(folder.path)
            let walk = try #require(try SystemFontNameSource.walkRoot(folder, captured: original))
            try FileManager.default.removeItem(at: current)
            try FileManager.default.createSymbolicLink(at: current, withDestinationURL: second)
            #expect(InstallerPathState(walk.path) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: walk.path) == ["A.ttf"])
            #expect(throws: InstallError.self) { try SystemFontNameSource.walkRoot(folder, captured: original) }
        }

        @Test func linkedRootMustStillNameTheCapturedFolderWhenTraversalBegins() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let alias = f.root.appendingPathComponent("linked-fonts")
            let absent = InstallerPathState(alias.path)
            #expect(try SystemFontNameSource.walkRoot(alias, captured: absent) == nil)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.fonts)
            let captured = InstallerPathState(alias.path)
            #expect(throws: InstallError.self) { try SystemFontNameSource.walkRoot(alias, captured: absent) }
            try FileManager.default.removeItem(at: alias)
            #expect(throws: InstallError.self) { try SystemFontNameSource.walkRoot(alias, captured: captured) }
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.fonts)
            #expect(try SystemFontNameSource.walkRoot(alias, captured: captured) != nil)
        }

        @Test(.enabled(if: TestEnv.appleFonts)) func completeSystemNameSnapshotExcludesRealUserFolders() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let source = SystemFontNameSource(
                registry: InstallTestRegistry(), folders: [(URL(fileURLWithPath: "/System/Library/Fonts"), .system)],
                userFontsFolder: f.fonts)
            let index = FontNameIndex(source: source)
            let entries = try index.entries()
            #expect(entries.contains { $0.postscriptName == "Helvetica-Bold" })
            var warm: [Duration] = []
            for _ in 0..<10 {
                let start = ContinuousClock.now
                _ = try index.entries()
                warm.append(start.duration(to: .now))
            }
            print("WP-403 system-only warm index median: \(warm.sorted()[5])")
        }

        @Test func transientRegistryOmissionDoesNotValidateAnIncompleteRebuild() throws {
            struct TransientRegistry: SystemFontRegistry {
                let path: String
                let reads = OSAllocatedUnfairLock(initialState: 0)
                func registeredFontFiles() -> [RegisteredFontFile] {
                    let read = reads.withLock {
                        $0 += 1; return $0
                    }
                    return read == 2 ? [] : [.init(path: path, postscriptNames: [])]
                }
                func registeredFaces(includeDisabled: Bool) -> [RegisteredFaceInfo] { [] }
                func menuVisiblePostScriptNames() -> Set<String> { [] }
            }
            let f = try InstallFixture(); defer { f.cleanup() }
            let registry = TransientRegistry(path: try f.source().path)
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts)
            let index = FontNameIndex(source: source)
            #expect(try index.entries().map(\.postscriptName) == [f.query.postscriptName])
            #expect(try index.entries().map(\.postscriptName) == [f.query.postscriptName])
        }

        @Test func rejectedSnapshotCannotFallBackToOldWarmEntries() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let file = f.fonts.appendingPathComponent("folder-only.ttf")
            try FileManager.default.copyItem(at: f.source(), to: file)
            let registry = FakeRegistry()
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts) {
                url, domain in
                let attempt = attempts.withLock {
                    $0 += 1; return $0
                }
                if attempt == 2 { registry.faces = [] }
                var read = SystemFontNameSource.extractEntries(at: url, domain: domain)
                if attempt > 1 {
                    for i in read.entries.indices { read.entries[i].postscriptName = "Updated" }
                }
                return read
            }
            let index = FontNameIndex(source: source)
            #expect(try index.entries().map(\.postscriptName) == [f.query.postscriptName])
            // The folder timestamp remains unchanged while a temporary registration forces a rebuild.
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 99)], ofItemAtPath: file.path)
            registry.faces = [.init(postscriptName: "Temporary", path: nil, priority: 1, enabled: false)]
            #expect(try index.entries().map(\.postscriptName) == ["Updated"])
            #expect(attempts.withLock { $0 } == 3)
        }

        @Test func retryPublishesTheNewEnumerationFingerprint() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let path = f.fonts.appendingPathComponent("test.ttf")
            try FileManager.default.copyItem(at: f.source(), to: path)
            let registry = FakeRegistry()
            let disabled = RegisteredFaceInfo(postscriptName: "Disabled", path: nil, priority: 1, enabled: false)
            registry.faces = [disabled]
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let source = SystemFontNameSource(registry: registry, folders: [], userFontsFolder: f.fonts) {
                url, domain in
                let first = calls.withLock {
                    $0 += 1; return $0 == 1
                }
                if first { registry.faces = [] }
                return SystemFontNameSource.extractEntries(at: url, domain: domain)
            }
            let whileDisabledIsAbsent = try source.nameEntries()
            #expect(!whileDisabledIsAbsent.contains { $0.postscriptName == "Disabled" })
            #expect(calls.withLock { $0 } == 2)
            let index = FontNameIndex(source: source)
            #expect(try index.entries().count == 1)
            registry.faces = [disabled]
            #expect(try index.entries().contains { $0.postscriptName == "Disabled" })
        }

        @Test func replacementDuringParsingCannotPoisonMovedFilesCache() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let old = f.fonts.appendingPathComponent("old.ttf")
            let moved = f.fonts.appendingPathComponent("moved.ttf")
            let other = InstallQuery(family: "Replacement", style: "Regular", postscriptName: "Replacement-Regular")
            let replacement = try f.source(query: other, file: "replace.ttf")
            try FileManager.default.copyItem(at: f.source(), to: old)
            let changed = OSAllocatedUnfairLock(initialState: false)
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                url, domain in
                if changed.withLock({
                    let first = !$0; $0 = true; return first
                }) {
                    do {
                        try FileManager.default.moveItem(at: old, to: moved)
                        try FileManager.default.copyItem(at: replacement, to: old)
                    } catch { Issue.record(error) }
                }
                return SystemFontNameSource.extractEntries(at: url, domain: domain)
            }
            let index = FontNameIndex(source: source)
            _ = try index.entries()
            index.invalidate()
            let entries = try index.entries()
            #expect(entries.count == 2)
            #expect(
                entries.first { $0.path?.hasSuffix("/moved.ttf") == true }?.postscriptName == f.query.postscriptName)
            #expect(entries.first { $0.path?.hasSuffix("/old.ttf") == true }?.postscriptName == other.postscriptName)
        }

        @Test func invalidatedRebuildCannotReplaceNewerResults() throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            try FileManager.default.copyItem(at: f.source(), to: f.fonts.appendingPathComponent("test.ttf"))
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            let source = SystemFontNameSource(registry: EmptyRegistry(), folders: [], userFontsFolder: f.fonts) {
                url, domain in
                let attempt = calls.withLock {
                    $0 += 1; return $0
                }
                let read = SystemFontNameSource.extractEntries(at: url, domain: domain)
                var entries = read.entries
                if attempt == 1 {
                    entered.signal()
                    #expect(resume.wait(timeout: .now() + 5) == .success)
                    for i in entries.indices { entries[i].postscriptName = "Stale" }
                }
                return (entries, read.complete)
            }
            let index = FontNameIndex(source: source)
            let expected = [f.query.postscriptName]
            DispatchQueue.global().async {
                #expect((try? index.entries().map(\.postscriptName)) == expected)
                finished.signal()
            }
            try #require(entered.wait(timeout: .now() + 5) == .success)
            index.invalidate()
            #expect((try? index.entries().map(\.postscriptName)) == expected)
            resume.signal()
            try #require(finished.wait(timeout: .now() + 5) == .success)
            #expect((try? index.entries().map(\.postscriptName)) == expected)
            #expect(calls.withLock { $0 } == 2)
        }

        @Test func concurrentConflictChecksCompleteCleanly() async throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            let installer = f.installer()
            _ = try await installer.install(f.source(), expecting: f.query)
            let other = InstallQuery(
                family: f.family + " Other", style: "Regular", postscriptName: f.query.postscriptName + "Other")
            try await withThrowingTaskGroup(of: (Bool, InstallConflict).self) { group in
                for index in 0..<16 {
                    let query = index.isMultiple(of: 2) ? f.query : other
                    group.addTask { (index.isMultiple(of: 2), try await installer.conflict(for: query)) }
                }
                var count = 0
                for try await (matches, result) in group {
                    count += 1
                    switch (matches, result) {
                    case (false, .noConflict), (true, .replaceOurs): break
                    default: Issue.record("Unexpected conflict result: \(result)")
                    }
                }
                #expect(count == 16)
            }
        }

        @Test(.enabled(if: TestEnv.appleFonts && TestEnv.enginePython != nil)) func indexBudgets() async throws {
            let f = try InstallFixture(); defer { f.cleanup() }
            // S6b targets a stock Mac with up to 50 user fonts. Fill both
            // non-system domains without reading either real installation folder.
            let local = f.root.appendingPathComponent("Local")
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            let tag = TestEnv.tag()
            let specimens = (0..<80).map { n in
                FontSpec(file: "Bench\(n).ttf", family: "Index \(tag) \(n)", postscriptName: "Index\(tag)-\(n)")
            }
            let users = try FixtureFonts.build(Array(specimens.prefix(50)), in: f.fonts)
            let locals = try FixtureFonts.build(Array(specimens.dropFirst(50)), in: local)
            var registered: [URL] = []
            defer { for url in registered { ProcessScopeFonts.unregister(url) } }
            for url in users + locals {
                try ProcessScopeFonts.register(url)
                registered.append(url)
            }
            let registry = InstallTestRegistry(including: [f.fonts, local])
            let installer = f.installer(
                registry: registry,
                systemFolders: [(URL(fileURLWithPath: "/System/Library/Fonts"), .system), (local, .local)])
            let start = ContinuousClock.now
            #expect(try await installer.conflict(for: f.query) == .noConflict)
            let cold = start.duration(to: .now)
            var warm: [Duration] = []
            for _ in 0..<20 {
                let start = ContinuousClock.now
                #expect(try await installer.conflict(for: f.query) == .noConflict)
                warm.append(start.duration(to: .now))
            }
            let median = warm.sorted()[warm.count / 2]
            _ = try await installer.install(f.source(), expecting: f.query)
            let postInstallQuery = InstallQuery(
                family: f.family + " Next", style: "Regular", postscriptName: f.query.postscriptName + "Next")
            let postInstallStart = ContinuousClock.now
            #expect(try await installer.conflict(for: postInstallQuery) == .noConflict)
            let postInstall = postInstallStart.duration(to: .now)
            let files = registry.nameRegistrations().files
            let names = Set(files.flatMap(\.postscriptNames))
            #expect(Set(specimens.compactMap(\.postscriptName)).isSubset(of: names))
            #expect(users.count == 50 && locals.count == 30)
            // Check the same installer outside the timed window. Match only
            // the internal name so a family match cannot hide a missing record.
            for spec in specimens {
                let name = try #require(spec.postscriptName)
                let query = InstallQuery(family: "Unrelated \(tag)", style: "Regular", postscriptName: name)
                #expect(try await installer.conflict(for: query) == .block(.internalNameInUse(postscriptName: name)))
            }
            print(
                "WP-403 name index cold=\(cold), warm median=\(median), post-install=\(postInstall), registered files=\(files.count), temporary user=\(users.count), local=\(locals.count)"
            )
            #expect(cold <= .seconds(1.5))
            #expect(median <= .milliseconds(50))
            let factor = max(0.1, Double(ProcessInfo.processInfo.environment["FP_PERF_FACTOR"] ?? "1") ?? 1)
            #expect(postInstall <= .seconds(0.25 * factor))
        }
    }
}
