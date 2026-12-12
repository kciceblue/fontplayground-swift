import CoreText
import Darwin
import Foundation
import os

struct InstallerFileStat: Hashable, Sendable {
    struct Identity: Hashable, Sendable { let device: Int32; let inode: UInt64 }
    let identity: Identity
    let isRegular: Bool
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int
    init?(_ path: String) {
        var value = stat()
        guard stat(path, &value) == 0 else { return nil }
        self.init(value)
    }
    init(_ value: Darwin.stat) {
        identity = .init(device: value.st_dev, inode: value.st_ino)
        isRegular = value.st_mode & S_IFMT == S_IFREG
        size = value.st_size; modifiedSeconds = value.st_mtimespec.tv_sec; modifiedNanos = value.st_mtimespec.tv_nsec
        changedSeconds = value.st_ctimespec.tv_sec; changedNanos = value.st_ctimespec.tv_nsec
    }
    static func directlyInside(_ file: URL, folder: URL) -> Bool {
        guard let parent = Self(file.deletingLastPathComponent().path), let target = Self(folder.path) else {
            return false
        }
        return parent.identity == target.identity
    }
    static func inside(_ file: URL, folder: URL) -> Bool {
        guard Self(file.path) != nil, let target = Self(folder.path) else { return false }
        var ancestor = file.deletingLastPathComponent()
        while true {
            guard let identity = Self(ancestor.path)?.identity else { return false }
            if identity == target.identity { return true }
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path { return false }
            ancestor = parent
        }
    }
}

/// Preserve the actual error for missing entries. A later access error must not
/// validate an earlier observation that there was no file.
enum InstallerPathState: Equatable, Sendable {
    case present(InstallerFileStat)
    case unavailable(Int32)
    init(_ path: String) {
        var info = stat()
        if stat(path, &info) == 0 { self = .present(InstallerFileStat(info)) } else { self = .unavailable(errno) }
    }
    func validationError(for expected: InstallerFileStat) -> Int32? {
        switch self {
        case .present(let actual): actual == expected ? nil : EAGAIN
        case .unavailable(let code): code
        }
    }
}

public struct SystemFontNameSource: FontNameSource {
    struct Fingerprint: Equatable, Sendable {
        var stamps: [Data: InstallerPathState]
        var firstPaths: [InstallerFileStat.Identity: Data]
        var names: [Data: Set<String>]
        var roots: [InstallerPathState]
        var disabledFaces: Set<RegisteredFaceInfo>
    }
    struct CachedFontFile: Sendable {
        let stat: InstallerFileStat
        let path: String
        let domain: FontDomain
        let entries: [FontNameEntry]
    }
    private struct FontFileCandidate: Sendable {
        let url: URL
        let path: String
        let stat: InstallerFileStat
        let domain: FontDomain
    }

    let registry: any SystemFontRegistry
    let folders: [(URL, FontDomain)]
    let userFontsFolder: URL
    typealias ParsedNames = (entries: [FontNameEntry], complete: Bool)
    private typealias CandidateRead = (entries: [FontNameEntry], complete: Bool, probe: FontDiscovery.FormatProbe?)
    private let parseFile: @Sendable (URL, FontDomain) -> ParsedNames

    public init(registry: any SystemFontRegistry, folders: [(URL, FontDomain)], userFontsFolder: URL) {
        self.init(
            registry: registry, folders: folders, userFontsFolder: userFontsFolder,
            parseFile: Self.extractEntries(at:domain:))
    }
    init(
        registry: any SystemFontRegistry, folders: [(URL, FontDomain)], userFontsFolder: URL,
        parseFile: @escaping @Sendable (URL, FontDomain) -> ParsedNames
    ) {
        self.registry = registry; self.folders = folders; self.userFontsFolder = userFontsFolder
        self.parseFile = parseFile
    }
    public static func fold(_ string: String) -> String {
        string.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: nil)
    }
    public func nameEntries() throws -> [FontNameEntry] {
        // Direct callers, including supplemental sources, need the same retry and failure semantics.
        try FontNameIndex(source: self).entries()
    }
    static func walkRoot(_ folder: URL, captured: InstallerPathState) throws(InstallError) -> URL? {
        func failure(_ code: Int32) -> InstallError {
            .fileSystem(operation: "read", message: "\(folder.path) — \(String(cString: strerror(code)))")
        }
        // A temporarily unlinked root can reappear before publication with the same
        // target stamp. Only skip it when the original observation also saw ENOENT.
        var root = stat()
        if stat(folder.path, &root) != 0 {
            let code = errno
            if code == ENOENT && captured == .unavailable(ENOENT) { return nil }
            throw failure(code == ENOENT ? EAGAIN : code)
        }
        guard captured == .present(InstallerFileStat(root)) else { throw failure(EAGAIN) }
        guard root.st_mode & S_IFMT == S_IFDIR else { throw failure(ENOTDIR) }
        // A parent can be a link even when the final component is a directory.
        // Always enumerate the verified physical destination.
        let resolved = folder.resolvingSymlinksInPath()
        if let code = InstallerPathState(resolved.path).validationError(for: InstallerFileStat(root)) {
            throw failure(code)
        }
        return resolved
    }

    // A registered link can point elsewhere just for the duration of a CoreText
    // call. Parse its verified destination, keeping the observed spelling for
    // conflict decisions and file existence checks.
    private func parse(_ candidate: FontFileCandidate) -> CandidateRead {
        let target = candidate.url.resolvingSymlinksInPath()
        if let code = InstallerPathState(target.path).validationError(for: candidate.stat) {
            return ([], false, .unreadable(errno: code))
        }
        var parsed = parseFile(target, candidate.domain)
        if parsed.complete {
            do {
                parsed.complete = try Self.coversDeclaredFaces(
                    at: target, stamp: candidate.stat, entries: parsed.entries)
            } catch let failure as MetadataReadFailure {
                return ([], false, .unreadable(errno: failure.code))
            } catch {
                return ([], false, .sfnt)
            }
        }
        // The format verdict must cover the exact destination read by CoreText.
        // A different file at the alias cannot excuse an incomplete font read.
        let probe: FontDiscovery.FormatProbe?
        if parsed.entries.isEmpty || !parsed.complete {
            probe = FontDiscovery.probeFormat(target.path) { InstallerFileStat($0) == candidate.stat }
        } else {
            probe = nil
        }
        if let code = InstallerPathState(target.path).validationError(for: candidate.stat) {
            return ([], false, .unreadable(errno: code))
        }
        for index in parsed.entries.indices {
            parsed.entries[index].path = candidate.path
            parsed.entries[index].sourceNameTable = nil
        }
        return (parsed.entries, parsed.complete, probe)
    }

    private struct MetadataReadFailure: Error { let code: Int32 }

    // NATIVE-M2: several named instances of one variable face cannot account
    // for a different missing face. Verify the base name of a variable font
    // and every member of a collection independently of CoreText's expansion.
    private static func coversDeclaredFaces(
        at url: URL, stamp: InstallerFileStat, entries: [FontNameEntry]
    ) throws -> Bool {
        let file = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { throw MetadataReadFailure(code: errno) }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0 else { throw MetadataReadFailure(code: errno) }
        guard InstallerFileStat(info) == stamp else { throw MetadataReadFailure(code: EAGAIN) }
        func readBytes(_ offset: Int, _ count: Int) throws -> Data {
            guard count > 0, offset >= 0, offset + count <= stamp.size else { throw NameTableError.malformed }
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { raw in
                var done = 0
                while done < count {
                    let n = pread(file, raw.baseAddress! + done, count - done, off_t(offset + done))
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw MetadataReadFailure(code: n == 0 ? EIO : errno) }
                    done += n
                }
            }
            return data
        }
        func number(_ bytes: Data, at offset: Int, width: Int = 4) -> Int {
            bytes[offset..<(offset + width)].reduce(0) { ($0 << 8) | Int($1) }
        }
        // CoreText can get a registered suitcase's descriptors and names
        // from its resource fork even when the data fork is empty.
        guard stamp.size >= 4 else { return !entries.isEmpty }
        let header = try readBytes(0, min(12, Int(stamp.size)))
        guard MacServicesConstants.sfntMagics.contains(UInt32(number(header, at: 0))) else {
            return !entries.isEmpty
        }
        guard header.count == 12 else { return false }
        let collection = header.prefix(4) == Data("ttcf".utf8)
        let offsets: [Int]
        if collection {
            let count = number(header, at: 8)
            guard count > 0, count <= entries.count else { return false }
            let raw = try readBytes(12, 4 * count)
            offsets = (0..<count).map { number(raw, at: 4 * $0) }
        } else {
            offsets = [0]
        }
        // CoreText can put variation attributes on the base descriptor too.
        // Different TTC members may share a PostScript name but have different
        // localized names. Count each descriptor only against its own table.
        struct Member: Hashable {
            let name: String
            let table: Data
        }
        let maximum = 3 * Int(UInt16.max)
        var available: [Member: Int] = [:]
        for descriptor in entries {
            guard let bytes = descriptor.sourceNameTable else { continue }
            let member = Member(name: descriptor.postscriptName, table: bytes.prefix(maximum))
            available[member, default: 0] += 1
        }
        for offset in offsets {
            let sfnt = try collection ? readBytes(offset, 12) : header
            let tables = number(sfnt, at: 4, width: 2)
            let directory = try readBytes(offset + 12, tables * 16)
            let records = stride(from: 0, to: directory.count, by: 16)
            guard
                let entry = records.first(where: {
                    number(directory, at: $0) == 0x6E61_6D65  // name
                })
            else { return false }
            let start = number(directory, at: entry + 8), size = number(directory, at: entry + 12)
            guard start + size <= stamp.size else { return false }
            // Storage base, string offset and length are all UInt16.
            let data = try readBytes(start, min(size, maximum))
            if !collection && !records.contains(where: { number(directory, at: $0) == 0x6676_6172 }) {
                // Static fonts can share a PostScript name but differ in localized names.
                // CoreText may synthesize a name so compare the table itself.
                return !entries.isEmpty && entries.allSatisfy { $0.sourceNameTable?.prefix(maximum) == data }
            }
            guard let name = try NameTable(data: data, nameIDs: [6]).preferred(nameID: 6) else { return false }
            let member = Member(name: name, table: data)
            guard let remaining = available[member], remaining > 0 else { return false }
            available[member] = remaining - 1
        }
        return true
    }

    func buildSnapshot(
        reusing previousCache: [InstallerFileStat.Identity: CachedFontFile]
    ) -> (
        entries: [FontNameEntry], fileCache: [InstallerFileStat.Identity: CachedFontFile], stable: Bool,
        fingerprint: Fingerprint, extraStamps: [Data: InstallerPathState], readFailure: InstallError?
    ) {
        let (registered, faces) = registrations()
        let observed = fingerprint(registered: registered, faces: faces)
        var paths = registered.map(\.path) + faces.compactMap(\.path)
        var extraStamps: [Data: InstallerPathState] = [:]
        // The platform may have no user or local fonts folder. Once a root exists,
        // an interrupted traversal cannot serve as evidence that a name is free.
        let walkFailure = OSAllocatedUnfairLock<InstallError?>(initialState: nil)
        for (folder, captured) in zip(folders.map(\.0) + [userFontsFolder], observed.roots) {
            let walkRoot: URL
            do {
                guard let checked = try Self.walkRoot(folder, captured: captured) else { continue }
                walkRoot = checked
            } catch {
                return ([], [:], false, observed, extraStamps, error)
            }
            guard
                let walk = FileManager.default.enumerator(
                    at: walkRoot, includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles, .skipsPackageDescendants],
                    errorHandler: { url, error in
                        walkFailure.withLock {
                            $0 = .fileSystem(operation: "read", message: "\(url.path) — \(error.localizedDescription)")
                        }
                        return false
                    })
            else {
                let issue = CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: folder.path])
                let failure =
                    walkFailure.withLock { $0 } ?? .fileSystem(operation: "read", message: issue.localizedDescription)
                return ([], [:], false, observed, extraStamps, failure)
            }
            // Enumerate the verified physical root, then classify descendants by
            // their configured ancestors. A link can cross font domains.
            let linked = !walkRoot.path.utf8.elementsEqual(folder.path.utf8)
            for case let url as URL in walk {
                let path: String
                if linked {
                    // The enumerator can spell the absolute prefix differently
                    // (for example /private/var vs /var). Its level is relative.
                    let relative = url.pathComponents.suffix(walk.level).joined(separator: "/")
                    path = folder.appendingPathComponent(relative).path(percentEncoded: false)
                } else {
                    path = url.path(percentEncoded: false)
                }
                if url.hasDirectoryPath {
                    let state = InstallerPathState(path)
                    extraStamps[Data(path.utf8)] = state
                    if case .unavailable(let code) = state {
                        let message = "\(path) — \(String(cString: strerror(code)))"
                        return ([], [:], false, observed, extraStamps, .fileSystem(operation: "read", message: message))
                    }
                } else if MacServicesConstants.fontExtensions.contains(url.pathExtension.lowercased()) {
                    paths.append(path)
                }
            }
            if let failure = walkFailure.withLock({ $0 }) {
                return ([], [:], false, observed, extraStamps, failure)
            }
        }
        var seen: Set<InstallerFileStat.Identity> = []
        var expectedNames: [InstallerFileStat.Identity: Set<String>] = [:]
        var nonFonts = 0, unavailable = 0
        // All faces in one directory share identity-based containment; cache only for this snapshot.
        var containment: [Data: (user: Bool, injected: FontDomain?)] = [:]
        var candidates: [FontFileCandidate] = []
        candidates.reserveCapacity(paths.count)
        var visited: Set<Data> = []
        for path in paths {
            let key = Data(path.utf8)
            guard visited.insert(key).inserted else { continue }
            let url = URL(fileURLWithPath: path)
            // Candidate selection and the fingerprint must use the very same stat,
            // including an observed absence. Supplemental paths get a missing sentinel.
            let registered = observed.stamps[key] != nil
            let stamp = observed.stamps[key] ?? InstallerPathState(path)
            if !registered { extraStamps[key] = stamp }
            let stat: InstallerFileStat
            switch stamp {
            case .present(let file): stat = file
            case .unavailable(ENOENT):
                unavailable += 1
                continue
            case .unavailable(let code):
                let message = "\(path) — \(String(cString: strerror(code)))"
                return ([], [:], false, observed, extraStamps, .fileSystem(operation: "read", message: message))
            }
            if let expected = observed.names[key] {
                expectedNames[stat.identity, default: []].formUnion(expected)
            }
            guard seen.insert(stat.identity).inserted else { continue }
            guard stat.isRegular else { nonFonts += 1; continue }
            let parent = Data(url.deletingLastPathComponent().path.utf8)
            let location: (user: Bool, injected: FontDomain?)
            if let cached = containment[parent] {
                location = cached
            } else {
                location = (
                    InstallerFileStat.inside(url, folder: userFontsFolder),
                    folders.first { InstallerFileStat.inside(url, folder: $0.0) }?.1
                )
                containment[parent] = location
            }
            let domain = FontDomain.classify(
                path: url.standardizedFileURL.path,
                isInsideUserFolder: location.user,
                injectedDomain: location.injected,
                isRegistered: registered)
            candidates.append(.init(url: url, path: path, stat: stat, domain: domain))
        }

        var entriesByCandidate = [CandidateRead](repeating: ([], false, nil), count: candidates.count)
        var toParse: [(index: Int, candidate: FontFileCandidate)] = []
        for (index, candidate) in candidates.enumerated() {
            if let cached = previousCache[candidate.stat.identity], cached.stat == candidate.stat {
                if cached.path.utf8.elementsEqual(candidate.path.utf8) && cached.domain == candidate.domain {
                    entriesByCandidate[index] = (cached.entries, true, nil)
                } else {
                    entriesByCandidate[index] = (
                        cached.entries.map { entry in
                            var updated = entry
                            updated.path = candidate.path
                            updated.domain = candidate.domain
                            return updated
                        }, true, nil
                    )
                }
            } else {
                toParse.append((index, candidate))
            }
        }

        if toParse.count == 1 {
            let item = toParse[0]
            entriesByCandidate[item.index] = parse(item.candidate)
        } else if toParse.count > 1 {
            let workItems = toParse
            let workerCount = max(1, min(ProcessInfo.processInfo.activeProcessorCount, workItems.count))
            let nextWorkIndex = OSAllocatedUnfairLock(initialState: 0)
            let parsedBatches = OSAllocatedUnfairLock(initialState: [(Int, CandidateRead)]())
            DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                var localBatch: [(Int, CandidateRead)] = []
                while true {
                    let current = nextWorkIndex.withLock { index -> Int in
                        let value = index
                        index += 1
                        return value
                    }
                    guard current < workItems.count else { break }
                    let item = workItems[current]
                    localBatch.append((item.index, self.parse(item.candidate)))
                }
                if !localBatch.isEmpty {
                    parsedBatches.withLock { [localBatch] in $0.append(contentsOf: localBatch) }
                }
            }
            for (index, entries) in parsedBatches.withLock({ $0 }) {
                entriesByCandidate[index] = entries
            }
        }

        var nextCache: [InstallerFileStat.Identity: CachedFontFile] = [:]
        nextCache.reserveCapacity(candidates.count)
        var result: [FontNameEntry] = []
        result.reserveCapacity(candidates.count)
        var stable = true
        var readFailure: InstallError?
        var incomplete = 0
        for (index, candidate) in candidates.enumerated() {
            let (entries, complete, probe) = entriesByCandidate[index]
            // A path can change owners while other files are being parsed. Never bind names to the wrong inode.
            if let code = InstallerPathState(candidate.path).validationError(for: candidate.stat) {
                stable = false
                if readFailure == nil {
                    readFailure = .fileSystem(
                        operation: "read", message: "\(candidate.path) — \(String(cString: strerror(code)))")
                }
                NSLog("Font changed during name indexing: %@", candidate.url.lastPathComponent)
                continue
            }
            result.append(contentsOf: entries)
            let expected = expectedNames[candidate.stat.identity]
            let names = Set(entries.map(\.postscriptName))
            let completeNames = !names.isEmpty && !names.contains("") && (expected?.isSubset(of: names) ?? true)
            guard complete, completeNames else {
                // Non-font files with a font suffix can occupy an install destination. They have
                // no names to index. A real font with a failed descriptor/table read needs a retry.
                if entries.isEmpty && expected == nil && probe == .other {
                    nonFonts += 1
                } else {
                    incomplete += 1
                    stable = false
                    if readFailure == nil {
                        let message: String
                        if case .unreadable(let code) = probe {
                            message = "\(candidate.path) — \(String(cString: strerror(code)))"
                        } else {
                            let issue = CocoaError(
                                .fileReadCorruptFile, userInfo: [NSFilePathErrorKey: candidate.path])
                            message = "\(candidate.path) — \(issue.localizedDescription)"
                        }
                        readFailure = .fileSystem(operation: "read", message: message)
                    }
                }
                continue
            }
            nextCache[candidate.stat.identity] = .init(
                stat: candidate.stat, path: candidate.path, domain: candidate.domain, entries: entries)
        }
        if incomplete > 0 || nonFonts > 0 || unavailable > 0 {
            NSLog(
                "Font name index: %ld incomplete reads, %ld non-fonts, %ld unavailable paths", incomplete, nonFonts,
                unavailable)
        }
        for face in faces where !face.enabled && face.path == nil {
            let family = Self.fold(face.familyName)
            result.append(
                .init(
                    path: nil, domain: .other, postscriptName: face.postscriptName,
                    familyKeys: family.isEmpty ? [] : [family], fullNameKeys: [], displayFamily: face.familyName,
                    displayStyle: "", displayFullName: ""))
        }
        return (result, nextCache, stable, observed, extraStamps, readFailure)
    }
    static func extractEntries(at url: URL, domain: FontDomain) -> ParsedNames {
        var complete = true
        var tables: [Data: (families: Set<String>, fullNames: Set<String>)] = [:]
        var result: [FontNameEntry] = []
        for descriptor in CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] ?? [] {
            func string(_ key: CFString) -> String {
                CTFontDescriptorCopyAttribute(descriptor, key) as? String ?? ""
            }
            let font = CTFontCreateWithFontDescriptor(descriptor, 0, nil)
            let data = CTFontCopyTable(font, CTFontTableTag(kCTFontTableName), []) as Data?
            var keys: (families: Set<String>, fullNames: Set<String>) = ([], [])
            if let data {
                if let cached = tables[data] {
                    keys = cached
                } else {
                    if let parsed = try? NameTable.conflictNameKeys(in: data, fold: Self.fold) {
                        keys = parsed
                    } else {
                        complete = false
                    }
                    tables[data] = keys
                }
            } else {
                complete = false
            }
            let family = string(kCTFontFamilyNameAttribute); let full = string(kCTFontDisplayNameAttribute)
            let familyKey = Self.fold(family); let fullKey = Self.fold(full)
            if !familyKey.isEmpty { keys.families.insert(familyKey) }
            if !fullKey.isEmpty { keys.fullNames.insert(fullKey) }
            var entry = FontNameEntry(
                path: url.path, domain: domain, postscriptName: string(kCTFontNameAttribute),
                familyKeys: keys.families, fullNameKeys: keys.fullNames,
                displayFamily: family, displayStyle: string(kCTFontStyleNameAttribute), displayFullName: full)
            entry.sourceNameTable = data
            result.append(entry)
        }
        return (result, complete && !result.isEmpty)
    }
    private func registrations() -> (files: [RegisteredFontFile], faces: [RegisteredFaceInfo]) {
        if let combined = registry as? any NameRegistrationSource { return combined.nameRegistrations() }
        return (registry.registeredFontFiles(), registry.registeredFaces(includeDisabled: true))
    }
    func fingerprint() -> Fingerprint {
        let (files, faces) = registrations()
        return fingerprint(registered: files, faces: faces)
    }
    private func fingerprint(registered: [RegisteredFontFile], faces: [RegisteredFaceInfo]) -> Fingerprint {
        var stamps: [Data: InstallerPathState] = [:]
        var firstPaths: [InstallerFileStat.Identity: Data] = [:]
        var names: [Data: Set<String>] = [:]
        // Only the first spelling of each inode affects the selected path and
        // domain. Reordering unrelated registry entries must not invalidate a hit.
        func observe(_ path: String) -> Data {
            let key = Data(path.utf8)
            if stamps[key] == nil {
                let state = InstallerPathState(path)
                stamps[key] = state
                if case .present(let stamp) = state, firstPaths[stamp.identity] == nil {
                    firstPaths[stamp.identity] = key
                }
            }
            return key
        }
        for file in registered {
            let key = observe(file.path)
            names[key, default: []].formUnion(file.postscriptNames.filter { !$0.isEmpty })
        }
        for face in faces {
            guard let path = face.path else { continue }
            let key = observe(path)
            // A registered path is evidence of a font even when CoreText lacks its name.
            if names[key] == nil { names[key] = [] }
            if !face.postscriptName.isEmpty { names[key]?.insert(face.postscriptName) }
        }
        let roots = (folders.map(\.0) + [userFontsFolder]).map { InstallerPathState($0.path) }
        return .init(
            stamps: stamps, firstPaths: firstPaths, names: names, roots: roots,
            disabledFaces: Set(faces.filter { !$0.enabled }))
    }
}
