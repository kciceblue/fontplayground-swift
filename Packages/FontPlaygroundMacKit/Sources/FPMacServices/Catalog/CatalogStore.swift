import Darwin
import FPCore
import FPEngineClient
import Foundation

extension FontCataloging {
    public func noteInstalled(_ fileURL: URL, replacing previous: [URL]) async throws -> CatalogSnapshot {
        for old in previous where !old.path.utf8.elementsEqual(fileURL.path.utf8) {
            _ = await noteRemoved(old)
        }
        return try await noteInstalled(fileURL)
    }
}

public actor CatalogStore: FontCataloging {
    private struct Working: Sendable {
        var files: [DiscoveredFile] = []
        var faces: [String: [FaceRecord]] = [:]
        var errors: [String: CatalogCache.Failure] = [:]
        var skipped: [(path: String, reason: SkipReason)] = []
        // Format skips have alias groups too. Keep them out of the face count,
        // but include them when a winner disappears or is replaced.
        var unsupported: [Data: DiscoveredFile] = [:]
        // Only a live refresh needs the read history. Its snapshot can lose
        // a skipped winner before cancellation decides which cache keys to invalidate.
        var rejectedDuringRefresh: [Data: DiscoveredFileStamp]?
        var records: [DiscoveredFile] { unsupported.isEmpty ? files : files + unsupported.values }
        mutating func skipUnsupported(_ file: DiscoveredFile) {
            let key = Data(file.path.utf8)
            for spelling in file.orderedPaths { rejectedDuringRefresh?[Data(spelling.utf8)] = file.stamp }
            clearTransientIssue(file.path)
            if !skipped.contains(where: { $0.reason == .unsupportedFormat && $0.path.utf8.elementsEqual(key) }) {
                skipped.append((file.path, .unsupportedFormat))
            }
            unsupported[key] = file
        }
        mutating func clearUnsupported(_ path: String) {
            let key = Data(path.utf8)
            skipped.removeAll { $0.reason == .unsupportedFormat && $0.path.utf8.elementsEqual(key) }
            unsupported.removeValue(forKey: key)
        }
        var folderIssues: [CatalogIssue] = []
        var menuVisible: Set<String> = []
        var registeredFaces: [RegisteredFaceInfo] = []
        var registeredFiles: [RegisteredFontFile] = []
        var registryIdentities = RegistryIdentities()
        var pathRanks: [Data: Int] = [:]
        var registryIssues: [Data: CatalogIssue] = [:]
        var transientIssues: [Data: CatalogIssue] = [:]
        // Stat can succeed while open/read fails. Identity reconciliation
        // alone is never evidence that such a failure has been resolved.
        var failedReads: Set<Data> = []
        mutating func recordReadFailure(_ path: String, code: Int32) {
            failedReads.insert(Data(path.utf8))
            reportChange(path, outcome: .failed(status: -1, errno: code))
        }
        mutating func clearTransientIssue(_ path: String) {
            let key = Data(path.utf8)
            failedReads.remove(key)
            transientIssues.removeValue(forKey: key)
        }
        mutating func reportChange(_ path: String, outcome: PathStatResult) {
            let key = Data(path.utf8)
            switch outcome {
            case .failed(let status, let code):
                transientIssues[key] = FontDiscovery.discoveryFailure(path, status: status, errno: code)
            case .regular:
                if failedReads.contains(key) { return }
                transientIssues[key] = FontDiscovery.discoveryFailure(path, status: -1, errno: EAGAIN)
            case .directory, .other:
                transientIssues[key] = FontDiscovery.discoveryFailure(path, status: 0, errno: 0)
            }
        }
        mutating func discard(_ paths: Set<String>) {
            files.removeAll { paths.contains($0.path) }
            for path in paths {
                faces.removeValue(forKey: path)
                errors.removeValue(forKey: path)
            }
        }
        mutating func recordDiscoveryIssues(_ issues: [CatalogIssue]) {
            for issue in issues {
                if case .unreadable(let path, _, _) = issue {
                    if registryIdentities[path] == .missing {
                        registryIssues[Data(path.utf8)] = issue
                    } else {
                        transientIssues[Data(path.utf8)] = issue
                    }
                } else {
                    folderIssues.append(issue)
                }
            }
        }
        mutating func refreshIdentities(using statPath: (String) -> PathStatResult, removing: String? = nil) {
            for file in unsupported.values {
                let path = file.path
                let outcome = statPath(path)
                if case .regular(let live) = outcome, live == file.stamp { continue }
                clearUnsupported(path)
                reportChange(path, outcome: outcome)
                // The format belongs to the observed file. Losing the first
                // spelling during cancellation does not undo a confirmed skip.
                if let survivor = file.orderedPaths.first(where: { statPath($0).stamp == file.stamp }) {
                    var retained = file
                    retained.path = survivor
                    skipUnsupported(retained)
                }
            }
            // A registry alias can retarget independently of the edited file. Reconcile once
            // per distinct path at a mutation or scan boundary, never per face or progress tick.
            for path in registryIdentities.keys {
                let key = Data(path.utf8)
                let outcome = statPath(path)
                if case .regular(let stamp) = outcome {
                    if registryIdentities[path]?.identity != stamp.identity {
                        // A registration can return or change identity. It is
                        // pending a scan until reconciliation finds its record.
                        registryIssues[key] = FontDiscovery.discoveryFailure(path, status: -1, errno: EAGAIN)
                    }
                    registryIdentities[path] = .found(stamp.identity)
                    // A current read error supersedes an earlier missing registration.
                    if failedReads.contains(key) { registryIssues.removeValue(forKey: key) }
                } else {
                    if removing?.utf8.elementsEqual(path.utf8) == true {
                        registryIssues.removeValue(forKey: key)
                    } else if registryIdentities[path]?.identity != nil || registryIssues[key] != nil {
                        if case .failed(let status, let code) = outcome {
                            registryIssues[key] = FontDiscovery.discoveryFailure(path, status: status, errno: code)
                        } else {
                            registryIssues[key] = FontDiscovery.discoveryFailure(path, status: 0, errno: 0)
                        }
                    }
                    registryIdentities[path] = .missing
                }
            }
        }
        mutating func reconcileRegistrations(using probes: PathStatCache? = nil, discovered: [DiscoveredFile] = []) {
            // A surviving link can change while a different spelling is being
            // scanned. Revalidate the entire group using this phase's probes.
            if let probes {
                let represented = Set(records.map(\.stamp))
                var aliases: [DiscoveredFileStamp: [String]] = [:]
                var seen = Set(records.map { Data($0.path.utf8) })
                // A cancelled refresh can retain a previous winner under an
                // identity whose new links were seen only by this discovery.
                let identities = Set(represented.map(\.identity))
                for file in records + discovered.filter({ identities.contains($0.stamp.identity) }) {
                    for path in file.orderedPaths where registryIdentities[path] == nil {
                        guard seen.insert(Data(path.utf8)).inserted else { continue }
                        let outcome = probes.stat(path)
                        if case .regular(let live) = outcome, represented.contains(live) {
                            aliases[live, default: []].append(path)
                        } else {
                            reportChange(path, outcome: outcome)
                        }
                    }
                }
                // A failed walked alias was removed from its old record. Put it
                // back under its live identity before retiring the diagnostic.
                for key in transientIssues.keys where pathRanks[key] != nil && !failedReads.contains(key) {
                    guard !seen.contains(key) else { continue }
                    let path = String(decoding: key, as: UTF8.self)
                    guard registryIdentities[path] == nil else { continue }
                    let outcome = probes.stat(path)
                    if case .regular(let live) = outcome, represented.contains(live) {
                        aliases[live, default: []].append(path)
                    } else if case .regular = outcome,
                        transientIssues[key] == FontDiscovery.discoveryFailure(path, status: -1, errno: EEXIST)
                    {
                        // A successful stat cannot resolve a conflicting spelling.
                        continue
                    } else {
                        reportChange(path, outcome: outcome)
                    }
                }
                for index in files.indices {
                    files[index].spellings = [files[index].path] + (aliases[files[index].stamp] ?? [])
                }
                for (key, file) in unsupported {
                    unsupported[key]?.spellings = [file.path] + (aliases[file.stamp] ?? [])
                }
            }
            // A recovered path is still missing from this snapshot until we have its
            // record. A new stat alone cannot supply the helper's result.
            if !registryIssues.isEmpty || !transientIssues.isEmpty {
                let represented = Set(records.map(\.stamp))
                let identities = Set(represented.map(\.identity))
                func unresolved(_ key: Data) -> Bool {
                    if failedReads.contains(key) { return true }
                    let path = String(decoding: key, as: UTF8.self)
                    if unsupported[key] != nil { return false }
                    if let registered = registryIdentities[path] {
                        guard let identity = registered.identity else { return true }
                        return !identities.contains(identity)
                    }
                    // A walked spelling can return under another live winner.
                    // Only clear its issue when its current stamp also matches.
                    guard let probes, case .regular(let stamp) = probes.stat(path) else { return true }
                    return !represented.contains(stamp)
                }
                registryIssues = registryIssues.filter { unresolved($0.key) }
                transientIssues = transientIssues.filter { unresolved($0.key) }
            }
            // PostScript names belong to the current identity at each registry path, even
            // when the installed file or a surviving hard link has another spelling.
            var registeredPaths: [DiscoveredFileStamp.Identity: [String]] = [:]
            for path in registryIdentities.keys {
                if let identity = registryIdentities[path]?.identity {
                    registeredPaths[identity, default: []].append(path)
                }
            }
            var names: [DiscoveredFileStamp.Identity: Set<String>] = [:]
            for source in registeredFiles {
                guard let identity = registryIdentities[source.path]?.identity else { continue }
                names[identity, default: []].formUnion(source.postscriptNames)
            }
            for face in registeredFaces where !face.enabled {
                guard let path = face.path, let identity = registryIdentities[path]?.identity else { continue }
                if names[identity] == nil { names[identity] = [] }
            }
            for index in files.indices {
                let identity = files[index].stamp.identity
                let registered = names[identity]
                // A recovered link can be the only remaining spelling on the next
                // removal. Keep the original global order even when groups converge.
                let known = files[index].orderedPaths.filter { registryIdentities[$0] == nil }
                var spellings = known + (registeredPaths[identity] ?? [])
                if !spellings.contains(where: { $0.utf8.elementsEqual(files[index].path.utf8) }) {
                    spellings.append(files[index].path)
                }
                files[index].spellings = spellings.sorted { lhs, rhs in
                    let left = pathRanks[Data(lhs.utf8)] ?? Int.max
                    let right = pathRanks[Data(rhs.utf8)] ?? Int.max
                    return left == right ? lhs.utf8.lexicographicallyPrecedes(rhs.utf8) : left < right
                }
                files[index].registeredPostscriptNames = registered?.sorted() ?? []
                if files[index].origin == .activated || files[index].origin == .extraFolder {
                    files[index].origin = registered != nil ? .activated : .extraFolder
                }
            }
        }
        func snapshot(
            complete: Bool, activity: CatalogActivity,
            fallbackResolveIdentity: (String) -> DiscoveredFileStamp.Identity? = { DiscoveredFileStamp($0)?.identity }
        ) -> CatalogSnapshot {
            let current = transientIssues.merging(registryIssues) { _, registry in registry }
            // A cancelled refresh can keep an old scan result under a path
            // with a newer discovery failure. Show the current error once.
            let scanErrors = errors.filter { current[Data($0.key.utf8)] == nil }
            let failures = current.values.filter { issue in
                guard case .unreadable(let path, _, _) = issue else { return true }
                return !folderIssues.contains { other in
                    if case .unreadable(let candidate, _, _) = other { return candidate.utf8.elementsEqual(path.utf8) }
                    return false
                }
            }.sorted { $0.englishText < $1.englishText }
            return CatalogBuilder.build(
                files: files, faces: faces, errors: scanErrors.mapValues { ($0.code, $0.message) },
                skipped: skipped, folderIssues: folderIssues + failures, menuVisible: menuVisible,
                registeredFaces: registeredFaces,
                generation: 0, isComplete: complete, activity: activity,
                resolveIdentity: { path in
                    if let cached = registryIdentities[path] { return cached.identity }
                    return fallbackResolveIdentity(path)
                })
        }
    }
    private typealias PrefetchedDiscovery = FontDiscovery.Baseline
    private struct BatchResult: Sendable {
        var files: [DiscoveredFile]
        var faces: [String: [FaceRecord]] = [:]
        var errors: [String: CatalogCache.Failure] = [:]
    }
    private let engine: any EngineRunning
    private let registry: any SystemFontRegistry
    private let configuration: CatalogConfiguration
    private let centers: [NotificationCenter]
    private var folders: [URL] = []
    private var snapshot = CatalogSnapshot.empty
    private var working = Working()
    private var cache: CatalogCache?
    private var beforeCacheRename: (@Sendable (URL) throws -> Void)?
    private var statPath: FolderWalker.StatFunction = FolderWalker.defaultStat
    private var fallbackResolveIdentity: @Sendable (String) -> DiscoveredFileStamp.Identity? = {
        DiscoveredFileStamp($0)?.identity
    }
    private var subscribers: [UUID: AsyncStream<CatalogSnapshot>.Continuation] = [:]
    private var active: Task<Void, Never>?
    private var activeNoteID: UUID?
    private var waitingNotes: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var shuttingDown = false
    private var activeWaiters: [UUID: CheckedContinuation<CatalogSnapshot, any Error>] = [:]
    private var queuedWaiters: [UUID: CheckedContinuation<CatalogSnapshot, any Error>] = [:]
    private var queuedMode: RefreshMode?
    private var observer: FontChangeObserver?
    private var debounce: Task<Void, Never>?
    private var lastFingerprint: String?
    private var changeGeneration = 0
    private(set) var refreshCount = 0
    private(set) var snapshotBuildCount = 0
    var queuedRefreshCount: Int { queuedWaiters.count }
    /// Paths whose faces or errors are held for the next snapshot; tests check none outlives its file entry.
    var retainedPaths: Set<String> { Set(working.faces.keys).union(working.errors.keys) }

    public init(
        engine: any EngineRunning, registry: any SystemFontRegistry = CoreTextFontRegistry(),
        configuration: CatalogConfiguration, notificationCenters: [NotificationCenter]? = nil
    ) {
        self.engine = engine; self.registry = registry; self.configuration = configuration
        centers = notificationCenters ?? [NotificationCenter.default, DistributedNotificationCenter.default()]
    }
    public func currentSnapshot() -> CatalogSnapshot { snapshot }
    public func snapshots() -> AsyncStream<CatalogSnapshot> {
        let id = UUID()
        return AsyncStream { continuation in
            subscribers[id] = continuation
            continuation.yield(snapshot)
            continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        }
    }
    private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id) }
    private func buildSnapshot(complete: Bool, activity: CatalogActivity) -> CatalogSnapshot {
        snapshotBuildCount += 1
        return working.snapshot(
            complete: complete, activity: activity, fallbackResolveIdentity: fallbackResolveIdentity)
    }
    private func publish(_ value: CatalogSnapshot) {
        var value = value
        value.generation = snapshot.generation + 1
        // Decide the revision against the published faces, never against the copy a refresh took when it started:
        // a noteInstalled or a progress tick may have published other faces since, and one revision must always mean
        // one face list (AppModel skips a revision it has applied). A copy of the published faces shares its storage,
        // so this check costs nothing for them.
        value.facesRevision = value.faces == snapshot.faces ? snapshot.facesRevision : snapshot.facesRevision + 1
        snapshot = value
        for continuation in subscribers.values { continuation.yield(value) }
    }
    public func extraFolders() -> [URL] { folders }
    public func setExtraFolders(_ values: [URL]) {
        var identities: Set<DiscoveredFileStamp.Identity> = []
        folders = values.filter { url in
            guard let stamp = DiscoveredFileStamp(url.path) else { return true }
            return identities.insert(stamp.identity).inserted
        }
    }
    public func refresh(_ mode: RefreshMode) async throws -> CatalogSnapshot {
        try await refresh(mode, prefetched: nil)
    }
    private func refresh(_ mode: RefreshMode, prefetched: PrefetchedDiscovery?) async throws -> CatalogSnapshot {
        guard !shuttingDown else { throw CancellationError() }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if active == nil {
                    activeWaiters[id] = continuation
                    start(mode, prefetched: prefetched)
                } else {
                    queuedWaiters[id] = continuation
                    if queuedMode != .full { queuedMode = mode }
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }
    private func cancelWaiter(_ id: UUID) {
        activeWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        queuedWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        // Review L2: a queued refresh nobody waits for any more must not start.
        if queuedWaiters.isEmpty { queuedMode = nil }
    }
    private func start(_ mode: RefreshMode, prefetched: PrefetchedDiscovery? = nil) {
        active = Task {
            let result: Result<CatalogSnapshot, any Error>
            do { result = .success(try await runRefresh(mode, prefetched: prefetched)) } catch {
                result = .failure(error)
            }
            finish(result)
        }
    }
    private func finish(_ result: Result<CatalogSnapshot, any Error>) {
        for waiter in activeWaiters.values { waiter.resume(with: result) }
        activeWaiters = [:]; active = nil
        if let mode = queuedMode {
            queuedMode = nil; activeWaiters = queuedWaiters; queuedWaiters = [:]
            start(mode)
        }
        if active == nil {
            for waiter in waitingNotes.values { waiter.resume() }
            waitingNotes.removeAll()
        }
    }
    /// Cancels the running refresh and returns once it has wound down, so its helper process has stopped (NATIVE-7).
    public func cancelRefresh() async {
        guard let running = active else { return }
        // A note owns the same serialization slot, but is an independent installation.
        let cancelActive = activeNoteID == nil || shuttingDown
        if cancelActive { running.cancel() }
        for waiter in activeWaiters.values { waiter.resume(throwing: CancellationError()) }
        for waiter in queuedWaiters.values { waiter.resume(throwing: CancellationError()) }
        activeWaiters = [:]; queuedWaiters = [:]; queuedMode = nil
        if cancelActive { await running.value }
    }
    /// Quit is terminal. A regular scan cancellation leaves installer work alone,
    /// but shutdown must also join any helper started by an installation note.
    public func shutdown() async {
        shuttingDown = true
        stopObservingSystemChanges()
        await cancelRefresh()
    }
    func setBeforeCacheRename(_ hook: (@Sendable (URL) throws -> Void)?) {
        beforeCacheRename = hook
        cache?.beforeRename = hook
    }
    func setStatPath(_ hook: @escaping FolderWalker.StatFunction) { statPath = hook }
    func setFallbackResolveIdentity(_ hook: @escaping @Sendable (String) -> DiscoveredFileStamp.Identity?) {
        fallbackResolveIdentity = hook
    }
    private func loadCache() async throws {
        if cache != nil { return }
        do {
            let hello = try await engine.hello()
            var value = CatalogCache(directory: configuration.cacheDirectory, readerVersion: hello.faceReaderVersion)
            value.beforeRename = beforeCacheRename
            value.load(); cache = value
        } catch is CancellationError { throw CancellationError() } catch {
            throw CatalogError.engineUnavailable(String(describing: error))
        }
    }
    private func saveCache() {
        guard cache?.isDirty == true else { return }
        do { try cache?.save() } catch { NSLog("Catalog cache save failed: %@", String(describing: error)) }
    }
    private func merge(_ batch: BatchResult) {
        for file in batch.files {
            working.clearTransientIssue(file.path)
            working.faces[file.path] = batch.faces[file.path] ?? []
            working.errors[file.path] = batch.errors[file.path]
            cache?.put(file, faces: batch.faces[file.path] ?? [], error: batch.errors[file.path])
        }
    }
    private func runRefresh(
        _ mode: RefreshMode, prefetched: PrefetchedDiscovery? = nil
    ) async throws -> CatalogSnapshot {
        refreshCount += 1
        let previous = snapshot, oldWorking = working
        var oldCache = cache
        var completed: [DiscoveredFile] = []
        var discovered: [DiscoveredFile] = []
        do {
            try await loadCache(); oldCache = cache; try Task.checkCancellation()
            let source = FontDiscovery(registry: registry, configuration: configuration, statPath: statPath)
            let baseline = prefetched ?? source.baseline(extraFolders: folders)
            let discovery = source.discover(extraFolders: folders, registrySnapshot: baseline.snapshot)
            discovered = discovery.files
            working = Working(
                files: [], skipped: discovery.skipped,
                menuVisible: discovery.menuVisible, registeredFaces: discovery.registeredFaces,
                registeredFiles: baseline.snapshot.registeredFontFiles,
                registryIdentities: discovery.registryIdentities, pathRanks: discovery.pathRanks)
            working.rejectedDuringRefresh = [:]
            working.recordDiscoveryIssues(discovery.issues)
            var misses: [DiscoveredFile] = []
            var reserved = Set(discovery.files.map(\.path))
            for file in discovery.files {
                if mode == .incremental, let hit = cache?.hit(file) {
                    working.files.append(file); working.faces[file.path] = hit.faces
                    working.errors[file.path] = hit.error
                    continue
                }
                // The first spelling may have vanished since discovery. Try
                // the other paths before dropping this file from the scan.
                for spelling in file.orderedPaths {
                    if spelling != file.path && reserved.contains(spelling) {
                        working.recordReadFailure(spelling, code: EEXIST)
                        continue
                    }
                    let format = FontDiscovery.probeFormat(spelling) { DiscoveredFileStamp(stat: $0) == file.stamp }
                    if case .unreadable(let code) = format {
                        working.recordReadFailure(spelling, code: code)
                        continue
                    }
                    var candidate = file
                    if !spelling.utf8.elementsEqual(file.path.utf8) {
                        reserved.insert(spelling)
                        candidate.path = spelling
                        candidate.origin = .classify(
                            path: spelling,
                            isInsideUserFolder: DiscoveredFileStamp.inside(
                                URL(fileURLWithPath: spelling), folder: configuration.userFontsFolder),
                            isRegistered: working.registryIdentities[spelling]?.identity == file.stamp.identity)
                    }
                    if format == .sfnt {
                        working.files.append(candidate); misses.append(candidate)
                    } else {
                        working.skipUnsupported(candidate)
                    }
                    break
                }
            }
            var initial = previous
            initial.isComplete = false; initial.activity = .refreshing(.init(filesDone: 0, filesTotal: misses.count))
            publish(initial)
            var batches: [[DiscoveredFile]] = [], batch: [DiscoveredFile] = [], bytes: Int64 = 0
            for file in misses {
                if !batch.isEmpty
                    && (batch.count >= max(1, configuration.batchMaxFiles)
                        || bytes + file.stamp.size > configuration.batchMaxBytes)
                {
                    batches.append(batch); batch = []; bytes = 0
                }
                batch.append(file); bytes += file.stamp.size
            }
            if !batch.isEmpty { batches.append(batch) }
            let engine = self.engine
            let concurrentBatches = min(max(1, configuration.maxConcurrentScans), batches.count)
            let workerBudget = Self.scanWorkerBudget(concurrentBatches: concurrentBatches)
            var done = 0
            var lastPublish = ContinuousClock.now
            try await withThrowingTaskGroup(of: BatchResult.self) { group in
                var next = 0
                func enqueue() {
                    let files = batches[next]; next += 1
                    group.addTask { try await Self.scan(files, engine: engine, maxWorkers: workerBudget) }
                }
                for _ in 0..<concurrentBatches { enqueue() }
                while let result = try await group.next() {
                    try Task.checkCancellation()
                    merge(result); completed += result.files; done += result.files.count
                    if done < misses.count && lastPublish.duration(to: .now) >= configuration.publishInterval {
                        // Rows follow a running scan (ui/picker.py:33), so a tick carries the batches done so far.
                        publish(
                            buildSnapshot(
                                complete: false, activity: .refreshing(.init(filesDone: done, filesTotal: misses.count))
                            ))
                        lastPublish = .now
                    }
                    if next < batches.count { enqueue() }
                }
            }
            try Task.checkCancellation()
            if !misses.isEmpty {
                // All batches are now done. A cached winner displaced during
                // recovery must also supersede its previous record on cancellation.
                // Include skipped groups: recovery can discover that one of
                // them became a supported font and finish reading it.
                completed = working.records
                let probes = PathStatCache(statPath: statPath)
                try await revalidateWinners(using: probes) { file in
                    try await Self.scan([file], engine: engine, maxWorkers: 1)
                }
                try Task.checkCancellation()
                working.refreshIdentities(using: probes.stat)
                working.reconcileRegistrations(using: probes)
            } else {
                working.reconcileRegistrations()
            }
            cache?.prune(keeping: Set(working.files.map(\.path)))
            working.rejectedDuringRefresh = nil
            let final = buildSnapshot(complete: true, activity: .idle)
            if !misses.isEmpty {
                // AC-401-14: subscribers need a terminal N/N tick even when a single batch finishes immediately.
                var progress = final
                progress.isComplete = false
                progress.activity = .refreshing(.init(filesDone: done, filesTotal: misses.count))
                publish(progress)
            }
            publish(final)
            if cache?.isDirty == true { saveCache() }
            lastFingerprint = baseline.fingerprint
            return snapshot
        } catch is CancellationError {
            // Keep the previous catalog visible and add only fully completed batches, but describe the system as this
            // refresh discovered it: menu visibility, disabled faces, skips and folder issues are already current.
            let partial = working
            working = oldWorking
            working.skipped = partial.skipped; working.folderIssues = partial.folderIssues
            working.unsupported = partial.unsupported
            working.menuVisible = partial.menuVisible; working.registeredFaces = partial.registeredFaces
            working.registeredFiles = partial.registeredFiles
            working.registryIdentities = partial.registryIdentities
            working.pathRanks = partial.pathRanks
            // Keep earlier faces visible, but their alternative spellings
            // must still belong to the current discovery scope.
            for index in working.files.indices {
                working.files[index].spellings.removeAll { partial.pathRanks[Data($0.utf8)] == nil }
            }
            working.registryIssues = partial.registryIssues
            working.transientIssues = partial.transientIssues
            working.failedReads = partial.failedReads
            // A file can change while a batch is blocked. Compare retained records to the current
            // target of each registry path, including aliases of the path chosen by discovery.
            let probes = PathStatCache(statPath: statPath)
            working.refreshIdentities(using: probes.stat)
            let attemptedPaths = Set(completed.map(\.path))
            let finishedIDs = Set(completed.map(\.stamp.identity))
            // Validate before deciding which previous entries to discard. A
            // vanished alias cannot displace an earlier still-live spelling.
            var finished: [DiscoveredFile] = []
            for file in partial.files where finishedIDs.contains(file.stamp.identity) {
                let outcome = probes.stat(file.path)
                if case .regular(let current) = outcome, current == file.stamp {
                    finished.append(file)
                } else {
                    cache?.removeValues(forKeys: [file.path])
                    working.reportChange(file.path, outcome: outcome)
                }
            }
            // A confirmed format skip supersedes the old face at this path
            // just as a completed scan does. Never retain both incarnations.
            // This is targeted invalidation, not pruning. Even with no complete
            // batches a later size/mtime hit must not restore a rejected font.
            let unreadablePaths = working.failedReads.map { String(decoding: $0, as: UTF8.self) }
            var rejectedPaths = unreadablePaths
            var rejectedSpellings = Set<Data>()
            // The live snapshot drops a vanished skip, but its earlier
            // format verdict still invalidates the cache if the path returns.
            for (key, stamp) in partial.rejectedDuringRefresh ?? [:] {
                let path = String(decoding: key, as: UTF8.self)
                if let live = probes.stat(path).stamp, live != stamp { continue }
                rejectedSpellings.insert(key)
                rejectedPaths.append(path)
            }
            let invalidated = cache?.removeValues(forKeys: rejectedPaths) ?? 0
            let resolved = finished + working.unsupported.values
            let finishedPaths = Set(resolved.map(\.path))
            var confirmedAliases = rejectedSpellings
            for file in resolved {
                for path in file.orderedPaths where !path.utf8.elementsEqual(file.path.utf8) {
                    if case .regular(let current) = probes.stat(path), current == file.stamp {
                        confirmedAliases.insert(Data(path.utf8))
                    }
                }
            }
            let recoveredIDs = Set(resolved.map(\.stamp.identity))
            working.discard(
                Set(
                    working.files.filter {
                        // Keep an earlier live spelling when recovery of a
                        // different spelling of this file was interrupted.
                        finishedPaths.contains($0.path) || recoveredIDs.contains($0.stamp.identity)
                            || confirmedAliases.contains(Data($0.path.utf8))
                            || ((attemptedPaths.contains($0.path) || finishedIDs.contains($0.stamp.identity))
                                && probes.stat($0.path).stamp != $0.stamp)
                    }.map(\.path)))
            for file in finished {
                working.clearTransientIssue(file.path)
                working.files.append(file)
                working.faces[file.path] = partial.faces[file.path];
                working.errors[file.path] = partial.errors[file.path]
            }
            working.reconcileRegistrations(using: probes, discovered: discovered)
            publish(buildSnapshot(complete: false, activity: .idle))
            if (!completed.isEmpty || invalidated > 0) && cache?.isDirty == true { saveCache() }
            throw CancellationError()
        } catch {
            working = oldWorking; cache = oldCache
            var restored = previous; restored.activity = .idle; publish(restored)
            throw error
        }
    }
    private static func fatal(_ error: any Error) -> Bool {
        guard let error = error as? EngineError else { return false }
        return switch error {
        case .helperNotFound, .launchFailed, .incompatibleHelper: true;
        default: false
        }
    }
    /// Caps per-helper worker processes so concurrent scan batches never oversubscribe CPU cores or RAM.
    static func scanWorkerBudget(
        concurrentBatches: Int, processorCount: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> Int {
        let totalBudget = min(4, max(1, processorCount))
        return max(1, totalBudget / max(1, concurrentBatches))
    }
    private static func scan(
        _ files: [DiscoveredFile], engine: any EngineRunning, maxWorkers: Int
    ) async throws -> BatchResult {
        var result = BatchResult(files: files)
        let paths = Set(files.map(\.path))
        do {
            for try await event in engine.scan(files: files.map(\.path), maxWorkers: maxWorkers) {
                try Task.checkCancellation()
                switch event {
                case .face(let face): if paths.contains(face.path) { result.faces[face.path, default: []].append(face) }
                case .fileError(let error):
                    if paths.contains(error.path) {
                        result.errors[error.path] = .init(code: error.code.rawValue, message: error.message)
                    }
                default: break
                }
            }
            try Task.checkCancellation()
            for file in files where result.faces[file.path] == nil && result.errors[file.path] == nil {
                result.errors[file.path] = .init(code: "no_faces", message: "The font reader returned no faces.")
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            if fatal(error) { throw CatalogError.engineUnavailable(String(describing: error)) }
            let unresolved = files.filter { result.faces[$0.path] == nil && result.errors[$0.path] == nil }
            if files.count == 1 {
                if let file = unresolved.first {
                    result.errors[file.path] = .init(code: "helper_failed", message: String(describing: error))
                }
            } else if !unresolved.isEmpty {
                let middle = max(1, unresolved.count / 2)
                for half in [Array(unresolved.prefix(middle)), Array(unresolved.dropFirst(middle))] where !half.isEmpty
                {
                    let retry = try await scan(half, engine: engine, maxWorkers: maxWorkers)
                    result.faces.merge(retry.faces) { _, new in new };
                    result.errors.merge(retry.errors) { _, new in new }
                }
            }
        }
        return result
    }
    private struct Recovery {
        var spellings: [String] = []
        var deferred: [DiscoveredFile] = []
    }

    // A scan can outlive a symlink target. Give displaced identities one chance to
    // recover under a live spelling, then surface continued churn without looping.
    private func revalidateWinners(
        using probes: PathStatCache, deferred: [DiscoveredFile] = [], scan: (DiscoveredFile) async throws -> BatchResult
    ) async rethrows {
        func changed(_ file: DiscoveredFile) -> Bool {
            guard case .regular(let stamp) = probes.stat(file.path) else { return true }
            return stamp != file.stamp
        }
        var attempted = Set<DiscoveredFileStamp.Identity>()
        var affected = Set<Data>()
        var pending = deferred
        while !Task.isCancelled {
            let displaced = working.records.filter { changed($0) }
            if displaced.isEmpty && pending.isEmpty { break }
            // Another winner can move during an awaited scan. Give each
            // original identity one recovery attempt, even if it moves late.
            // Retire rejected records before suspending for cancellation safety.
            let invalid = Set(displaced.map(\.path))
            working.discard(invalid)
            for file in displaced { working.clearUnsupported(file.path) }
            for file in pending + displaced {
                affected.insert(Data(file.path.utf8))
                affected.formUnion(file.orderedPaths.map { Data($0.utf8) })
            }
            cache?.removeValues(forKeys: invalid)
            let recoverable = pending + displaced.filter { attempted.insert($0.stamp.identity).inserted }
            if recoverable.isEmpty { break }
            pending = try await removeRecords(recoverable, replacing: nil, identity: nil, using: probes, scan: scan)
                .deferred
        }
        guard !Task.isCancelled, !affected.isEmpty else { return }
        let represented = Set(working.records.map(\.stamp))
        for key in affected {
            let path = String(decoding: key, as: UTF8.self)
            let outcome = probes.stat(path)
            if case .regular(let stamp) = outcome, represented.contains(stamp) { continue }
            working.reportChange(path, outcome: outcome)
        }
    }

    // When a winning alias is retargeted, keep its original font under a surviving spelling.
    // Collection reading and licence classification depend on the path. Scan a surviving
    // spelling in its own right before caching it, even if its inode and timestamp match.
    private func removeRecords(
        _ removed: [DiscoveredFile], replacing path: String?, identity: DiscoveredFileStamp.Identity?,
        using probes: PathStatCache, installation: DiscoveredFileStamp? = nil,
        scan: (DiscoveredFile) async throws -> BatchResult
    ) async rethrows -> Recovery {
        var recoveryResult = Recovery()
        let paths = Set(removed.map(\.path))
        guard !removed.isEmpty, !Task.isCancelled else { return recoveryResult }
        let affected = Set(removed.map(\.stamp.identity))
        // Use the original discovery order across groups. A previously missing registry
        // path may now resolve to an existing file, even before its next metadata update.
        let known = Set(removed.flatMap(\.orderedPaths).map { Data($0.utf8) })
        // A retained face from a cancelled scan can still be displayed, but
        // only current candidates or explicit installs are eligible for recovery.
        let ranked = working.pathRanks.sorted(by: { $0.value < $1.value })
        func currentGroups() -> [DiscoveredFileStamp.Identity: [String]] {
            var groups: [DiscoveredFileStamp.Identity: [String]] = [:]
            for (key, _) in ranked {
                let candidate = String(decoding: key, as: UTF8.self)
                if path?.utf8.elementsEqual(candidate.utf8) == true { continue }
                let outcome = probes.stat(candidate)
                guard case .regular(let stamp) = outcome else {
                    if known.contains(key) { working.reportChange(candidate, outcome: outcome) }
                    continue
                }
                guard stamp.identity == identity || affected.contains(stamp.identity) else {
                    // Keep a retargeted winner in reconciliation even when
                    // the destination is already represented by another file.
                    if known.contains(key) { working.reportChange(candidate, outcome: outcome) }
                    continue
                }
                groups[stamp.identity, default: []].append(candidate)
            }
            return groups
        }
        var groups = currentGroups()
        var groupsMayHaveChanged = false
        var reserved = Set(working.files.map(\.path)).subtracting(paths)
        if identity != nil, let path { reserved.insert(path) }
        // Unrelated winners are checked together at the validation boundary.
        // Other spellings, including missing registrations, can return ahead
        // of a lower-ranked survivor while an earlier file is being read.
        let occupied = Set(reserved.map { Data($0.utf8) })
        let alternates = ranked.filter { !occupied.contains($0.key) && path?.utf8.elementsEqual($0.key) != true }
        var result = BatchResult(files: [])
        var unsupported: [DiscoveredFile] = []
        recovery: for old in removed where old.stamp.identity != identity {
            var tried = Set<Data>()
            while true {
                guard var choices = groups[old.stamp.identity],
                    var spelling = choices.first(where: { !tried.contains(Data($0.utf8)) })
                else {
                    // A later survivor can move during a helper call. Look
                    // for a new spelling only if its known paths ran out.
                    guard groupsMayHaveChanged else { break }
                    groups = currentGroups()
                    groupsMayHaveChanged = false
                    continue
                }
                if groupsMayHaveChanged, let rank = working.pathRanks[Data(spelling.utf8)] {
                    for (key, order) in alternates {
                        if order >= rank { break }
                        guard !tried.contains(key) else { continue }
                        let candidate = String(decoding: key, as: UTF8.self)
                        guard case .regular(let stamp) = probes.stat(candidate),
                            stamp.identity == old.stamp.identity
                        else { continue }
                        spelling = candidate
                        choices.insert(candidate, at: 0)
                        break
                    }
                }
                tried.insert(Data(spelling.utf8))
                let outcome = probes.stat(spelling)
                guard case .regular(let stamp) = outcome, stamp.identity == old.stamp.identity else {
                    working.reportChange(spelling, outcome: outcome)
                    continue
                }
                guard !reserved.contains(spelling) else {
                    // Another winner can vacate this spelling during a prior
                    // helper call. Retry only after retiring the stale owner,
                    // so both identities are considered together.
                    if spelling != path,
                        (working.files + result.files).contains(where: {
                            $0.path == spelling && probes.stat($0.path).stamp != $0.stamp
                        })
                    {
                        recoveryResult.deferred.append(old)
                        continue recovery
                    }
                    working.transientIssues[Data(spelling.utf8)] =
                        FontDiscovery.discoveryFailure(spelling, status: -1, errno: EEXIST)
                    continue
                }
                let survivor = DiscoveredFile(
                    path: spelling,
                    origin: .classify(
                        path: spelling,
                        isInsideUserFolder: DiscoveredFileStamp.inside(
                            URL(fileURLWithPath: spelling), folder: configuration.userFontsFolder), isRegistered: false),
                    stamp: stamp, registeredPostscriptNames: [], spellings: choices)
                // Even an unchanged inode can now contain an unsupported format.
                switch FontDiscovery.probeFormat(spelling, validating: { DiscoveredFileStamp(stat: $0) == stamp }) {
                case .sfnt: break
                case .other:
                    if path == nil {
                        working.skipUnsupported(survivor)
                    } else {
                        unsupported.append(survivor)
                    }
                    continue recovery
                case .unreadable(let code):
                    working.recordReadFailure(spelling, code: code)
                    continue
                }
                let scanned = try await scan(survivor)
                guard !Task.isCancelled else { return Recovery() }
                probes.invalidate()
                // Revalidate the next choice on demand. A successful scan
                // need not stat every unrelated file in the catalog.
                groupsMayHaveChanged = true
                let live = probes.stat(spelling)
                guard case .regular(let current) = live, current == stamp else {
                    // The helper read an unstable target. Try the next link, never cache
                    // these records under the old identity.
                    working.reportChange(spelling, outcome: live)
                    cache?.removeValues(forKeys: [spelling])
                    continue
                }
                reserved.insert(spelling)
                if path == nil {
                    // Refresh winners were already retired. Preserve each complete
                    // replacement if a later scan is cancelled. A fatal error rolls
                    // the entire refresh back to its original working set and cache.
                    working.files.append(survivor)
                    merge(scanned)
                } else {
                    result.files.append(survivor)
                    result.faces[spelling] = scanned.faces[spelling]
                    result.errors[spelling] = scanned.errors[spelling]
                }
                break
            }
        }
        if let path {
            // If the install vanished, keep its previous aliases for validation.
            // The scans of other displaced identities completed independently.
            var retired = removed
            if let installation, probes.stat(path).stamp != installation {
                retired.removeAll { $0.stamp.identity == installation.identity }
            }
            let retiredPaths = Set(retired.map(\.path))
            working.discard(retiredPaths)
            for old in retired { working.clearUnsupported(old.path) }
            cache?.removeValues(forKeys: retiredPaths.filter { $0 != path })
        }
        for file in unsupported { working.skipUnsupported(file) }
        working.files.append(contentsOf: result.files)
        merge(result)
        if groupsMayHaveChanged && identity != nil { groups = currentGroups() }
        recoveryResult.spellings = identity.flatMap { groups[$0] } ?? []
        return recoveryResult
    }

    // Notes can suspend in the helper just like full refreshes. Use the same active slot
    // so observations queue a fresh enumeration instead of publishing across that gap.
    private func serializedNote<Value: Sendable>(
        _ update: @escaping @Sendable (isolated CatalogStore) async -> Value
    ) async -> Value? {
        let id = UUID()
        return await withTaskCancellationHandler {
            while active != nil {
                guard !shuttingDown, !Task.isCancelled else { return nil }
                await withCheckedContinuation { waitingNotes[id] = $0 }
            }
            guard !shuttingDown, !Task.isCancelled else { return nil }
            return await withCheckedContinuation { continuation in
                activeNoteID = id
                active = Task {
                    let previous = working, previousCache = cache
                    let result = shuttingDown || Task.isCancelled ? nil : await update(self)
                    let interrupted = shuttingDown || Task.isCancelled
                    if interrupted { working = previous; cache = previousCache }
                    activeNoteID = nil
                    finish(.success(snapshot))
                    continuation.resume(returning: interrupted ? nil : result)
                }
            }
        } onCancel: {
            Task { await self.cancelNote(id) }
        }
    }
    private func cancelNote(_ id: UUID) {
        // The owner can cancel its own note even while queued. A late callback
        // must never interrupt another owner's work in the same slot.
        waitingNotes.removeValue(forKey: id)?.resume()
        if activeNoteID == id { active?.cancel() }
    }
    public func noteInstalled(_ fileURL: URL) async throws -> CatalogSnapshot {
        try await noteInstalled(fileURL, replacing: [])
    }
    public func noteInstalled(_ fileURL: URL, replacing previous: [URL]) async throws -> CatalogSnapshot {
        let result: Result<CatalogSnapshot, any Error>? = await serializedNote { store in
            do { return .success(try await store.applyInstall(fileURL, replacing: previous)) } catch {
                return .failure(error)
            }
        }
        guard let result else { throw CancellationError() }
        return try result.get()
    }
    // Notes report a failed helper as a file issue. Full refreshes instead pass
    // the throwing scanner so a fatal failure restores the previous snapshot.
    private func scanForNote(_ file: DiscoveredFile) async -> BatchResult {
        do {
            try Task.checkCancellation()
            return try await Self.scan([file], engine: engine, maxWorkers: 1)
        } catch {
            return BatchResult(
                files: [file], errors: [file.path: .init(code: "helper_failed", message: String(describing: error))])
        }
    }
    // F13: CoreText and the installer can spell a directory differently.
    // Retire only names for the same directory entry, never unrelated hard links.
    private func retiredSpellings(_ urls: [URL], using probes: PathStatCache) -> Set<Data> {
        guard !urls.isEmpty else { return [] }
        var known: [Data: DiscoveredFileStamp.Identity] = [:]
        for file in working.records {
            for spelling in file.orderedPaths { known[Data(spelling.utf8)] = file.stamp.identity }
        }
        // A refresh between Trash and the install note can already have
        // reduced the registry's spelling to a missing-path issue.
        let candidates = Set(known.keys).union(working.registryIssues.keys).union(working.transientIssues.keys)
        var result: Set<Data> = []
        for url in urls {
            let path = url.standardized.path(percentEncoded: false)
            let key = Data(path.utf8)
            result.insert(key)
            let name = (path as NSString).lastPathComponent
            guard case .directory(let parent) = probes.stat((path as NSString).deletingLastPathComponent) else {
                continue
            }
            let oldID = working.registryIdentities[path]?.identity ?? known[key]
            for candidate in candidates where candidate != key {
                let alias = String(decoding: candidate, as: UTF8.self) as NSString
                let basename = alias.lastPathComponent
                if let oldID, let identity = known[candidate] {
                    guard oldID == identity else { continue }
                    if !basename.utf8.elementsEqual(name.utf8) {
                        // Case folding alone is insufficient proof of canonical
                        // equivalence on a normalization-sensitive volume.
                        guard basename.lowercased().utf8.elementsEqual(name.lowercased().utf8),
                            pathconf(alias.deletingLastPathComponent, _PC_CASE_SENSITIVE) == 0
                        else { continue }
                    }
                } else if !basename.utf8.elementsEqual(name.utf8) {
                    // A missing entry has no identity to prove equivalence.
                    continue
                }
                guard case .directory(let folder) = probes.stat(alias.deletingLastPathComponent),
                    folder.identity == parent.identity
                else { continue }
                result.insert(candidate)
            }
        }
        return result
    }
    private func clearRetiredIssues(_ keys: Set<Data>, using probes: PathStatCache) {
        for key in keys {
            let path = String(decoding: key, as: UTF8.self)
            guard case .failed(_, ENOENT) = probes.stat(path) else { continue }
            working.clearTransientIssue(path)
            working.registryIssues.removeValue(forKey: key)
            working.clearUnsupported(path)
            cache?.removeValues(forKeys: [path])
        }
    }
    private func applyInstall(_ fileURL: URL, replacing previous: [URL]) async throws -> CatalogSnapshot {
        let path = fileURL.standardized.path(percentEncoded: false)
        let probes = PathStatCache(statPath: statPath)
        if cache == nil {
            if previous.isEmpty {
                guard case .regular = probes.stat(path) else { throw CocoaError(.fileNoSuchFile) }
            }
            try await loadCache()
            probes.invalidate()
        }
        let stamp: DiscoveredFileStamp
        do {
            guard case .regular(let current) = probes.stat(path) else { throw CocoaError(.fileNoSuchFile) }
            for old in working.files where old.path == path && !old.path.utf8.elementsEqual(path.utf8) {
                if let live = probes.stat(old.path).stamp, live.identity != current.identity {
                    throw CocoaError(.fileWriteFileExists)
                }
            }
            stamp = current
        } catch {
            // The installer already moved these copies to Trash. Retire them
            // even if a queued installation can no longer enter the catalog.
            if !previous.isEmpty {
                let retired = retiredSpellings(previous, using: probes)
                try await finishInstall(retiring: retired, using: probes, complete: snapshot.isComplete)
            }
            throw error
        }
        var file = DiscoveredFile(
            path: path,
            origin: .classify(
                path: path,
                isInsideUserFolder: DiscoveredFileStamp.inside(
                    URL(fileURLWithPath: path), folder: configuration.userFontsFolder),
                isRegistered: false), stamp: stamp, registeredPostscriptNames: [])
        let result: BatchResult
        if let entry = cache?.hit(file) {
            result = BatchResult(
                files: [file], faces: [path: entry.faces], errors: entry.error.map { [path: $0] } ?? [:])
        } else {
            result = await scanForNote(file)
            try Task.checkCancellation()
            probes.invalidate()
        }
        // Discovery may retain a registry symlink instead of this path. Follow it again: a
        // symlink follows a replacement, whereas a hard link can still name the old file.
        let retired = retiredSpellings(previous, using: probes)
        let replaced = working.records.filter { old in
            old.stamp.identity == stamp.identity || old.path == path || probes.stat(old.path).stamp != old.stamp
        }
        var recovery = Recovery()
        if case .regular(let current) = probes.stat(path), current == stamp {
            recovery = await removeRecords(
                replaced, replacing: path, identity: stamp.identity, using: probes, installation: stamp,
                scan: scanForNote)
            try Task.checkCancellation()
            file.spellings = recovery.spellings
        }
        let key = Data(path.utf8)
        if working.pathRanks[key] == nil { working.pathRanks[key] = working.pathRanks.count }
        if !file.spellings.contains(where: { $0.utf8.elementsEqual(path.utf8) }) { file.spellings.append(path) }
        let live = probes.stat(path)
        if case .regular(let current) = live, current == stamp {
            working.clearUnsupported(path)
            working.files.append(file); merge(result)
            working.menuVisible.formUnion((result.faces[path] ?? []).compactMap(\.postscriptName))
        } else {
            cache?.removeValues(forKeys: [path])
            working.reportChange(path, outcome: live)
        }
        try await finishInstall(retiring: retired, using: probes, complete: true, deferred: recovery.deferred)
        return snapshot
    }
    private func finishInstall(
        retiring retired: Set<Data>, using probes: PathStatCache, complete: Bool,
        deferred: [DiscoveredFile] = []
    ) async throws {
        await revalidateWinners(using: probes, deferred: deferred, scan: scanForNote)
        try Task.checkCancellation()
        working.refreshIdentities(using: probes.stat)
        working.reconcileRegistrations(using: probes)
        clearRetiredIssues(retired, using: probes)
        publish(buildSnapshot(complete: complete, activity: .idle))
        if cache?.isDirty == true { saveCache() }
    }
    public func noteRemoved(_ fileURL: URL) async -> CatalogSnapshot {
        await serializedNote { store in await store.applyRemoval(fileURL) } ?? snapshot
    }
    private func applyRemoval(_ fileURL: URL) async -> CatalogSnapshot {
        let probes = PathStatCache(statPath: statPath)
        let retired = retiredSpellings([fileURL], using: probes)
        let path = fileURL.standardized.path(percentEncoded: false), identity = probes.stat(path).stamp?.identity
        // A rename can displace another winner at the same time. Recover all
        // affected identities together so a stale path never reserves a live one.
        let removed = working.records.filter { old in
            old.path.utf8.elementsEqual(path.utf8) || old.stamp.identity == identity
                || probes.stat(old.path).stamp != old.stamp
        }
        let recovery = await removeRecords(
            removed, replacing: path, identity: identity, using: probes, scan: scanForNote)
        guard !Task.isCancelled else { return snapshot }
        for index in working.files.indices {
            working.files[index].spellings.removeAll { $0.utf8.elementsEqual(path.utf8) }
        }
        for key in working.unsupported.keys {
            working.unsupported[key]?.spellings.removeAll { $0.utf8.elementsEqual(path.utf8) }
        }
        working.clearUnsupported(path)
        working.clearTransientIssue(path)
        if !working.files.contains(where: { $0.path == path }) { cache?.removeValues(forKeys: [path]) }
        await revalidateWinners(using: probes, deferred: recovery.deferred, scan: scanForNote)
        guard !shuttingDown, !Task.isCancelled else { return snapshot }
        working.refreshIdentities(using: probes.stat, removing: path)
        working.reconcileRegistrations(using: probes)
        clearRetiredIssues(retired, using: probes)
        publish(buildSnapshot(complete: snapshot.isComplete, activity: .idle))
        if cache?.isDirty == true { saveCache() }
        return snapshot
    }
    public func startObservingSystemChanges() {
        guard !shuttingDown, observer == nil else { return }
        observer = FontChangeObserver(centers: centers) { [weak self] in Task { await self?.systemFontsChanged() } }
    }
    public func stopObservingSystemChanges() {
        observer?.stop(); observer = nil; debounce?.cancel(); debounce = nil; changeGeneration += 1
    }
    func systemFontsChanged() {
        guard !shuttingDown else { return }
        changeGeneration += 1
        let generation = changeGeneration, delay = configuration.changeDebounce
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: delay); await self?.refreshForChange(generation) } catch {}
        }
    }
    private func refreshForChange(_ generation: Int) async {
        guard generation == changeGeneration else { return }
        let baseline = FontDiscovery(registry: registry, configuration: configuration, statPath: statPath)
            .baseline(extraFolders: folders)
        guard baseline.fingerprint != lastFingerprint else { return }
        do { _ = try await refresh(.incremental, prefetched: baseline) } catch {
            NSLog("Catalog refresh failed: %@", String(describing: error))
        }
    }
}
