import Darwin
import FPCore
import FPEngineClient
import Foundation
import Testing

@testable import FPMacServices

actor SnapshotLog {
    var values: [(ContinuousClock.Instant, CatalogSnapshot)] = []
    func record(_ snapshot: CatalogSnapshot) { values.append((.now, snapshot)) }
}
struct CatalogStoreTests {
    @Test func scanRunsInBoundedBatchesWithProgress() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        for i in 0..<100 { _ = try f.stub(String(format: "%03d.ttf", i)) }
        await f.engine.setDelay(.milliseconds(100))
        let store = await f.store(), log = SnapshotLog(), stream = await store.snapshots()
        let reader = Task { for await snapshot in stream { await log.record(snapshot) } }; defer { reader.cancel() }
        let snapshot = try await store.refresh(.incremental)
        try await eventually { await log.values.last?.1.isComplete == true }
        #expect(await f.engine.calls.map(\.count).sorted() == [4, 48, 48]); #expect(await f.engine.peak == 2)
        #expect(snapshot.counts.faces == 100); #expect(snapshot.isComplete); #expect(snapshot.activity == .idle)
        let intermediate = await log.values.filter {
            if case .refreshing = $0.1.activity { return true }; return false
        }
        let fractions = intermediate.compactMap {
            if case .refreshing(let p) = $0.1.activity { return p.fraction }; return nil
        }
        #expect(fractions == fractions.sorted()); #expect(fractions.last == 1)
        #expect(intermediate.allSatisfy { !$0.1.isComplete })
        for (a, b) in zip(intermediate, intermediate.dropFirst()) {
            #expect(a.0.duration(to: b.0) >= .milliseconds(18))
        }
    }
    @Test func scanReportsFacesFailuresAndProgress() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        for name in ["A.ttf", "B.otf", "C.ttf", "K.ttf", "V.ttf", "T.ttc", "broken.ttf"] { _ = try f.stub(name) }
        let t = f.fonts.appendingPathComponent("T.ttc").path
        var second = FakeEngine.face(t, name: "T-Second"); second.index = 1
        await f.engine.script([FakeEngine.face(t), second], path: t)
        let broken = f.fonts.appendingPathComponent("broken.ttf").path
        await f.engine.scriptError(.init(path: broken, code: .ioError, message: "broken"))
        let store = await f.store(), log = SnapshotLog(), stream = await store.snapshots()
        let reader = Task { for await value in stream { await log.record(value) } }; defer { reader.cancel() }
        let snapshot = try await store.refresh(.incremental)
        try await eventually { await log.values.last?.1.isComplete == true }
        #expect(snapshot.faces.count == 7);
        #expect(snapshot.issues == [.unreadable(path: broken, code: "io_error", message: "broken")])
        #expect(await log.values.contains { $0.1.activity == .refreshing(.init(filesDone: 7, filesTotal: 7)) })
    }
    @Test func helperFailuresAreIsolated() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        for i in 0..<9 { _ = try f.stub("good\(i).ttf") }
        let bad = try f.stub("bad.ttf"); await f.engine.setFailures([bad.path])
        let store = await f.store(), snapshot = try await store.refresh(.incremental)
        #expect(snapshot.faces.count == 9);
        #expect(
            snapshot.issues.contains {
                if case .unreadable(bad.path, "helper_failed", _) = $0 { return true }; return false
            })
        #expect(try f.entries()[bad.path] == nil)
        let before = try Data(contentsOf: f.cache.appendingPathComponent("catalog-v1.json"))
        await f.engine.setHelloError(FakeEngine.Failure())
        let unavailable = await f.store()
        await #expect(throws: CatalogError.self) { try await unavailable.refresh(.incremental) }
        #expect(await unavailable.currentSnapshot().faces.isEmpty)
        #expect(try Data(contentsOf: f.cache.appendingPathComponent("catalog-v1.json")) == before)
        await f.engine.setHelloError(nil); await f.engine.setThrowAtStart(EngineError.launchFailed("x"))
        await #expect(throws: CatalogError.self) { try await store.refresh(.incremental) }
        #expect(await store.currentSnapshot().faces == snapshot.faces)
        #expect(try Data(contentsOf: f.cache.appendingPathComponent("catalog-v1.json")) == before)
        await f.engine.setThrowAtStart(FakeEngine.Failure())
        let failed = try await store.refresh(.full)
        #expect(failed.counts.unreadableFiles == 10); #expect(failed.faces.isEmpty)
    }
    @Test func refreshRequestsAreCoalesced() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }; _ = try f.stub("A.ttf")
        await f.engine.blockNextScan()
        let store = await f.store(), first = Task { try await store.refresh(.incremental) }
        try await eventually { await f.engine.calls.count == 1 }
        let second = Task { try await store.refresh(.incremental) }, third = Task { try await store.refresh(.full) },
            fourth = Task { try await store.refresh(.incremental) }
        try await Task.sleep(for: .milliseconds(50)); await f.engine.release()
        let initial = try await first.value, next = try await second.value, full = try await third.value,
            last = try await fourth.value
        #expect(initial.generation < next.generation); #expect(next.generation == full.generation);
        #expect(full.generation == last.generation)
        #expect(await store.refreshCount == 2); #expect(await f.engine.calls.count == 2)
    }
    @Test func cancelKeepsCompletedWorkAndDoesNotPrune() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }; let old = try f.stub("old.ttf")
        var config = f.configuration; config.batchMaxFiles = 1; config.maxConcurrentScans = 1
        let store = await f.store(config: config); _ = try await store.refresh(.incremental)
        try FileManager.default.removeItem(at: old)
        let a = try f.stub("A.ttf"); _ = try f.stub("B.ttf"); _ = try f.stub("C.ttf")
        await f.engine.resetCalls(); await f.engine.blockScan(1)
        let first = Task { try await store.refresh(.incremental) }
        try await eventually { await f.engine.calls.count == 2 }
        let queued = Task { try await store.refresh(.full) }
        try await Task.sleep(for: .milliseconds(20)); await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await queued.value }
        try await eventually { await f.engine.cancelled.contains(1) }
        try await eventually { await store.currentSnapshot().activity == .idle }
        #expect(!(await store.currentSnapshot().isComplete)); #expect(await f.engine.calls.count == 2)
        #expect(Set(try f.entries().keys) == [old.path, a.path])
    }
    @Test func cancelledFirstScanKeepsTheCurrentDiscovery() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        _ = try f.stub("A.ttf"); _ = try f.stub("B.ttf")
        let gone = f.root.appendingPathComponent("gone.ttf").path
        f.registry.menuVisible = ["Stub-A", "Stub-B"]
        f.registry.files = [.init(path: gone, postscriptNames: ["Gone"])]
        var config = f.configuration; config.batchMaxFiles = 1; config.maxConcurrentScans = 1
        await f.engine.blockScan(1)
        let store = await f.store(config: config)
        let first = Task { try await store.refresh(.incremental) }
        try await eventually { await f.engine.calls.count == 2 }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await first.value }
        try await eventually { await store.currentSnapshot().activity == .idle }
        let snapshot = await store.currentSnapshot()
        let face = try #require(snapshot.face(postscriptName: "Stub-A"))
        #expect(!snapshot.isComplete && snapshot.annotations[face.key]?.hiddenFromMenus == false)
        #expect(snapshot.issues.contains(.unreadable(path: gone, code: "not_found", message: "File not found.")))
    }
    @Test func callerCancellationDoesNotCancelSharedRefresh() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }; _ = try f.stub("A.ttf")
        await f.engine.blockNextScan(); let store = await f.store()
        let first = Task { try await store.refresh(.incremental) }
        try await eventually { await f.engine.calls.count == 1 }
        first.cancel(); await #expect(throws: CancellationError.self) { try await first.value }
        #expect(await f.engine.cancelled.isEmpty)
        await f.engine.release(); try await eventually { await store.currentSnapshot().isComplete }
        #expect(await store.currentSnapshot().faces.count == 1)
    }
    @Test func install6IncrementalUpdateAfterOwnInstall() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }; let old = try f.stub("old.ttf")
        let store = await f.store(); _ = try await store.refresh(.incremental)
        let new = try f.stub("new.ttf"); await f.engine.resetCalls(); f.registry.resetCalls()
        let snapshot = try await store.noteInstalled(new)
        #expect(await f.engine.calls == [[new.path]]); #expect(f.registry.calls.isEmpty)
        let face = try #require(snapshot.face(postscriptName: "Stub-new"))
        #expect(snapshot.annotations[face.key]?.origin == .user);
        #expect(snapshot.annotations[face.key]?.hiddenFromMenus == false)
        #expect(Set(try f.entries().keys) == [old.path, new.path])
        await f.engine.resetCalls(); _ = await store.noteRemoved(new)
        #expect(await f.engine.calls.isEmpty); #expect(f.registry.calls.isEmpty)
        #expect(Set(try f.entries().keys) == [old.path]); #expect(await store.currentSnapshot().faces.count == 1)
    }
    @Test func extraFoldersAddRemoveAndReportAccess() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A/A.ttf"), b = try f.stub("B/B.ttf")
        var config = f.configuration; config.standardFolders = [f.root.appendingPathComponent("missing-standard")]
        let store = CatalogStore(engine: f.engine, registry: f.registry, configuration: config)
        await store.setExtraFolders([a.deletingLastPathComponent(), b.deletingLastPathComponent()])
        #expect(await f.engine.calls.isEmpty)
        #expect(try await store.refresh(.incremental).faces.count == 2)
        await store.setExtraFolders([a.deletingLastPathComponent()]); _ = try await store.refresh(.incremental)
        #expect(Set(try f.entries().keys) == [a.path])
        let missing = f.root.appendingPathComponent("missing")
        await store.setExtraFolders([missing, URL(string: "relative")!])
        let result = try await store.refresh(.incremental)
        #expect(result.issues.count == 2)
        #expect(result.issues.contains(.folderMissing(folder: missing.path)))
        let denied = a.deletingLastPathComponent(); #expect(chmod(denied.path, 0) == 0)
        defer { chmod(denied.path, 0o700) }
        await store.setExtraFolders([denied]); let inaccessible = try await store.refresh(.incremental)
        #expect(inaccessible.counts.inaccessibleFolders == 1);
        #expect(inaccessible.issues.contains(.noAccess(folder: denied.path)))
    }
    @Test func ownInstallPreservesUnnamedRegisteredOrigin() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("Activated.ttf", in: f.root.appendingPathComponent("outside"))
        f.registry.files = [.init(path: file.path, postscriptNames: [])]
        let store = await f.store(); _ = try await store.refresh(.incremental)
        f.registry.resetCalls(); await f.engine.resetCalls()
        let snapshot = try await store.noteInstalled(file)
        #expect(snapshot.annotations.values.first?.origin == .activated)
        #expect(f.registry.calls.isEmpty); #expect(await f.engine.calls.isEmpty)
    }
    @Test("Review M2: a font that cannot be opened is unreadable, not an unsupported format")
    func reviewM2UnreadableFontIsNotUnsupported() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let good = try f.stub("A.ttf"), locked = try f.stub("Locked.ttf")
        let short = try f.stub("Short.ttf", bytes: Data([0, 1]))
        #expect(chmod(locked.path, 0) == 0); defer { chmod(locked.path, 0o600) }
        let snapshot = try await f.store().refresh(.incremental)
        #expect(
            snapshot.issues.contains(.unreadable(path: locked.path, code: "io_error", message: "Permission denied.")))
        #expect(!snapshot.issues.contains(.skipped(path: locked.path, reason: .unsupportedFormat)))
        #expect(snapshot.issues.contains(.skipped(path: short.path, reason: .unsupportedFormat)))
        #expect(snapshot.counts.unreadableFiles == 1 && snapshot.counts.skippedFiles == 1)
        #expect(await f.engine.calls == [[good.path]])
    }
    @Test("Review L2: a cancelled queued refresh does not run") func reviewL2CancelledQueuedRefreshDoesNotRun()
        async throws
    {
        let f = try CatalogFixture(); defer { f.cleanup() }; _ = try f.stub("A.ttf")
        await f.engine.blockNextScan(); let store = await f.store()
        let first = Task { try await store.refresh(.incremental) }
        try await eventually { await f.engine.calls.count == 1 }
        let queued = Task { try await store.refresh(.full) }
        try await Task.sleep(for: .milliseconds(50)); queued.cancel()
        await #expect(throws: CancellationError.self) { try await queued.value }
        await f.engine.release(); _ = try await first.value
        // Queues behind a stray refresh if the cancelled one still runs; otherwise starts at once and hits the cache.
        _ = try await store.refresh(.incremental)
        #expect(await store.refreshCount == 2); #expect(await f.engine.calls.count == 1)
    }
    @Test("Review L4: an own install found under another path drops the old path's records")
    func reviewL4NoteInstalledDropsTheReplacedPath() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }; let old = try f.stub("A.ttf")
        let store = await f.store(); _ = try await store.refresh(.incremental)
        let alias = f.root.appendingPathComponent("outside/A.ttf")
        try FileManager.default.createDirectory(
            at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: old, to: alias)  // the same file identity under another path
        let snapshot = try await store.noteInstalled(alias)
        #expect(snapshot.faces.map(\.path) == [alias.path])
        #expect(await store.retainedPaths == [alias.path])
    }
    @Test func scanCoordinatesWorkerBudgetWithoutOversubscribing() async throws {
        #expect(CatalogStore.scanWorkerBudget(concurrentBatches: 1, processorCount: 8) == 4)
        #expect(CatalogStore.scanWorkerBudget(concurrentBatches: 2, processorCount: 8) == 2)
        #expect(CatalogStore.scanWorkerBudget(concurrentBatches: 3, processorCount: 8) == 1)
        #expect(CatalogStore.scanWorkerBudget(concurrentBatches: 2, processorCount: 4) == 2)
        #expect(CatalogStore.scanWorkerBudget(concurrentBatches: 3, processorCount: 4) == 1)
        #expect(CatalogStore.scanWorkerBudget(concurrentBatches: 2, processorCount: 2) == 1)
        #expect(CatalogStore.scanWorkerBudget(concurrentBatches: 1, processorCount: 1) == 1)

        let f = try CatalogFixture(); defer { f.cleanup() }
        for i in 0..<100 { _ = try f.stub(String(format: "%03d.ttf", i)) }
        await f.engine.setDelay(.milliseconds(100))
        let store = await f.store()
        _ = try await store.refresh(.incremental)
        let expected = CatalogStore.scanWorkerBudget(concurrentBatches: 2)
        let cpuBudget = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
        #expect(await f.engine.workerLimits == [expected, expected, expected])
        #expect(await f.engine.peakWorkerBudget <= max(2, cpuBudget))
        #expect(await f.engine.peak * expected <= max(2, cpuBudget))

        let single = try f.stub("single.ttf")
        await f.engine.resetCalls()
        _ = try await store.noteInstalled(single)
        #expect(await f.engine.workerLimits == [1])
    }
    @Test func warmIncrementalRefreshSkipsCacheSaveWhenClean() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let store = await f.store()
        _ = try await store.refresh(.incremental)
        let cacheURL = f.cache.appendingPathComponent("catalog-v1.json")
        let beforeStamp = try #require(DiscoveredFileStamp(cacheURL.path))
        let counter = RenameCounter()
        await store.setBeforeCacheRename { try counter.hook($0) }
        await f.engine.resetCalls()
        _ = try await store.refresh(.incremental)
        #expect(counter.count == 0)
        #expect(await f.engine.calls.isEmpty)
        let afterSameStore = try #require(DiscoveredFileStamp(cacheURL.path))
        #expect(afterSameStore.inode == beforeStamp.inode)
        #expect(afterSameStore.mtime == beforeStamp.mtime)

        let warmStore = await f.store()
        await warmStore.setBeforeCacheRename { try counter.hook($0) }
        _ = try await warmStore.refresh(.incremental)
        #expect(counter.count == 0)
        #expect(await f.engine.calls.isEmpty)
        let afterWarmStore = try #require(DiscoveredFileStamp(cacheURL.path))
        #expect(afterWarmStore.inode == beforeStamp.inode)
        #expect(afterWarmStore.mtime == beforeStamp.mtime)

        try FileManager.default.removeItem(at: b)
        _ = try await warmStore.refresh(.incremental)
        #expect(counter.count == 1)
        #expect(Set(try f.entries().keys) == [a.path])
        _ = try await warmStore.refresh(.incremental)
        #expect(counter.count == 1)

        var damaged = try f.cacheObject(), damagedEntries = try f.entries()
        var damagedEntry = try #require(damagedEntries[a.path] as? [String: Any])
        damagedEntry["faces"] = [["family": "missing path"]]
        damagedEntries[a.path] = damagedEntry
        damaged["entries"] = damagedEntries
        try f.writeCache(damaged)
        counter.reset()
        let repairStore = await f.store()
        await repairStore.setBeforeCacheRename { try counter.hook($0) }
        _ = try await repairStore.refresh(.incremental)
        #expect(counter.count == 1)
        _ = try await repairStore.refresh(.incremental)
        #expect(counter.count == 1)
    }
    @Test func failedCacheSaveRetriesOnLaterRefresh() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf")
        let store = await f.store()
        let counter = RenameCounter()
        counter.setThrow(true)
        await store.setBeforeCacheRename { try counter.hook($0) }
        _ = try await store.refresh(.incremental)
        let cacheURL = f.cache.appendingPathComponent("catalog-v1.json")
        #expect(counter.count == 1)
        #expect(!FileManager.default.fileExists(atPath: cacheURL.path))

        counter.setThrow(false)
        counter.reset()
        await f.engine.resetCalls()
        _ = try await store.refresh(.incremental)
        #expect(await f.engine.calls.isEmpty)
        #expect(counter.count == 1)
        #expect(Set(try f.entries().keys) == [a.path])

        _ = try await store.refresh(.incremental)
        #expect(counter.count == 1)
    }
    @Test func cancelledRefreshWithZeroCompletedBatchesSkipsCacheSave() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        _ = try f.stub("A.ttf")
        var config = f.configuration; config.batchMaxFiles = 1; config.maxConcurrentScans = 1
        let store = await f.store(config: config)
        _ = try await store.refresh(.incremental)
        let cacheURL = f.cache.appendingPathComponent("catalog-v1.json")
        let beforeStamp = try #require(DiscoveredFileStamp(cacheURL.path))
        let counter = RenameCounter()
        await store.setBeforeCacheRename { try counter.hook($0) }

        _ = try f.stub("B.ttf")
        await f.engine.resetCalls()
        await f.engine.blockScan(0)
        let task = Task { try await store.refresh(.incremental) }
        try await eventually { await f.engine.calls.count == 1 }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(counter.count == 0)
        let afterStamp = try #require(DiscoveredFileStamp(cacheURL.path))
        #expect(afterStamp.inode == beforeStamp.inode)
        #expect(afterStamp.mtime == beforeStamp.mtime)
    }
    @Test func noteInstalledUnchangedAndNoteRemovedUncachedSkipCacheSave() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf")
        let store = await f.store()
        _ = try await store.refresh(.incremental)
        let cacheURL = f.cache.appendingPathComponent("catalog-v1.json")
        let beforeStamp = try #require(DiscoveredFileStamp(cacheURL.path))
        let counter = RenameCounter()
        await store.setBeforeCacheRename { try counter.hook($0) }

        _ = try await store.noteInstalled(a)
        #expect(counter.count == 0)
        let afterInstall = try #require(DiscoveredFileStamp(cacheURL.path))
        #expect(afterInstall.inode == beforeStamp.inode)
        #expect(afterInstall.mtime == beforeStamp.mtime)

        _ = await store.noteRemoved(f.fonts.appendingPathComponent("uncached.ttf"))
        #expect(counter.count == 0)
        let afterMissingRemove = try #require(DiscoveredFileStamp(cacheURL.path))
        #expect(afterMissingRemove.inode == beforeStamp.inode)
        #expect(afterMissingRemove.mtime == beforeStamp.mtime)

        _ = await store.noteRemoved(a)
        #expect(counter.count == 1)
        #expect(try f.entries().isEmpty)
    }
    @Test func nonCancellationErrorRestoresCacheDirtyStateWithoutSaving() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        _ = try f.stub("A.ttf")
        let store = await f.store()
        _ = try await store.refresh(.incremental)
        let cacheURL = f.cache.appendingPathComponent("catalog-v1.json")
        let beforeStamp = try #require(DiscoveredFileStamp(cacheURL.path))
        let counter = RenameCounter()
        await store.setBeforeCacheRename { try counter.hook($0) }

        let b = try f.stub("B.ttf")
        await f.engine.setThrowAtStart(EngineError.launchFailed("x"))
        await #expect(throws: CatalogError.self) { try await store.refresh(.incremental) }
        #expect(counter.count == 0)
        let afterError = try #require(DiscoveredFileStamp(cacheURL.path))
        #expect(afterError.inode == beforeStamp.inode)
        #expect(afterError.mtime == beforeStamp.mtime)

        try FileManager.default.removeItem(at: b)
        await f.engine.setThrowAtStart(nil)
        _ = try await store.refresh(.incremental)
        #expect(counter.count == 0)
    }
    @Test func warmIncrementalRefreshTimingSkipsSaveIO() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        for i in 0..<200 { _ = try f.stub(String(format: "%03d.ttf", i)) }
        let coldStore = await f.store()
        _ = try await coldStore.refresh(.incremental)
        let cacheURL = f.cache.appendingPathComponent("catalog-v1.json")
        let beforeStamp = try #require(DiscoveredFileStamp(cacheURL.path))

        let warmStore = await f.store()
        let counter = RenameCounter()
        await warmStore.setBeforeCacheRename { try counter.hook($0) }
        await f.engine.resetCalls()
        let start = ContinuousClock.now
        let snapshot = try await warmStore.refresh(.incremental)
        let elapsed = start.duration(to: .now)
        print("Catalog warm incremental refresh (\(snapshot.faces.count) faces): \(elapsed), saves=\(counter.count)")
        #expect(snapshot.faces.count == 200)
        #expect(await f.engine.calls.isEmpty)
        #expect(counter.count == 0)
        let afterStamp = try #require(DiscoveredFileStamp(cacheURL.path))
        #expect(afterStamp.inode == beforeStamp.inode)
        #expect(afterStamp.mtime == beforeStamp.mtime)
    }
    @Test func progressTicksSkipFullCatalogRebuildAndPreserveFacesRevision() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        for i in 0..<100 { _ = try f.stub(String(format: "%03d.ttf", i)) }
        await f.engine.setDelay(.milliseconds(60))
        let store = await f.store(), log = SnapshotLog(), stream = await store.snapshots()
        let reader = Task { for await snapshot in stream { await log.record(snapshot) } }; defer { reader.cancel() }

        let first = try await store.refresh(.incremental)
        try await eventually { await log.values.last?.1.generation == first.generation }
        #expect(await store.snapshotBuildCount == 1)
        #expect(first.faces.count == 100 && first.facesRevision == 1 && first.isComplete)
        let firstIntermediate = await log.values.filter {
            if case .refreshing = $0.1.activity { return true }; return false
        }
        #expect(firstIntermediate.count >= 2)
        #expect(firstIntermediate.allSatisfy { $0.1.faces.isEmpty && $0.1.facesRevision == 0 && !$0.1.isComplete })

        let countBeforeSecond = await log.values.count
        let second = try await store.refresh(.full)
        try await eventually { await log.values.last?.1.generation == second.generation }
        #expect(await store.snapshotBuildCount == 2)
        #expect(second.facesRevision == 1)
        let secondIntermediate = await log.values.dropFirst(countBeforeSecond).filter {
            if case .refreshing = $0.1.activity { return true }; return false
        }
        #expect(secondIntermediate.count >= 2)
        #expect(secondIntermediate.allSatisfy { $0.1.faces.count == 100 && $0.1.facesRevision == 1 })

        _ = try f.stub("extra.ttf")
        await f.engine.setDelay(.zero)
        let third = try await store.refresh(.incremental)
        #expect(await store.snapshotBuildCount == 3)
        #expect(third.faces.count == 101 && third.facesRevision == 2)
    }
    @Test func cancelledRefreshBuildsSnapshotOnce() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        _ = try f.stub("A.ttf"); _ = try f.stub("B.ttf"); _ = try f.stub("C.ttf")
        var config = f.configuration
        config.batchMaxFiles = 1; config.maxConcurrentScans = 1; config.publishInterval = .milliseconds(5)
        await f.engine.blockScan(2)
        let store = await f.store(config: config)
        let task = Task { try await store.refresh(.incremental) }
        try await eventually { await f.engine.calls.count == 3 }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await task.value }
        let snapshot = await store.currentSnapshot()
        #expect(await store.snapshotBuildCount == 1)
        #expect(!snapshot.isComplete && snapshot.activity == .idle)
        #expect(snapshot.faces.count == 2 && snapshot.facesRevision == 1)
    }
    @Test func largeLibraryMultiBatchRefreshBuildsSnapshotOnce() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let fileCount = 200
        let facesPerFile = 10
        var registered: [RegisteredFaceInfo] = []
        registered.reserveCapacity(fileCount * facesPerFile)
        for i in 0..<fileCount {
            let url = try f.stub(String(format: "pack-%03d.ttc", i))
            let fileFaces = (0..<facesPerFile).map { idx -> FaceRecord in
                var face = FakeEngine.face(url.path, name: "Pack-\(i)-Face-\(idx)")
                face.index = idx
                face.family = String(format: "Pack Family %03d", i)
                return face
            }
            await f.engine.script(fileFaces, path: url.path)
            for face in fileFaces {
                registered.append(
                    .init(postscriptName: face.postscriptName!, path: url.path, priority: 100, enabled: true))
            }
        }
        f.registry.faces = registered
        var config = f.configuration
        config.batchMaxFiles = 48
        config.publishInterval = .milliseconds(10)
        let store = await f.store(config: config), log = SnapshotLog(), stream = await store.snapshots()
        let reader = Task { for await snapshot in stream { await log.record(snapshot) } }; defer { reader.cancel() }

        let start = ContinuousClock.now
        let snapshot = try await store.refresh(.incremental)
        let elapsed = start.duration(to: .now)
        try await eventually { await log.values.last?.1.generation == snapshot.generation }
        print(
            "Catalog 2000-face refresh: \(elapsed), builds=\(await store.snapshotBuildCount), faces=\(snapshot.faces.count)"
        )
        #expect(snapshot.faces.count == fileCount * facesPerFile)
        #expect(await store.snapshotBuildCount == 1)
        #expect(snapshot.facesRevision == 1)
        let intermediate = await log.values.filter {
            if case .refreshing = $0.1.activity { return true }; return false
        }
        #expect(intermediate.allSatisfy { $0.1.facesRevision == 0 && !$0.1.isComplete })
    }
}

private final class RenameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var invocations = 0
    private var shouldThrow = false
    var count: Int { lock.withLock { invocations } }
    func setThrow(_ value: Bool) { lock.withLock { shouldThrow = value } }
    func reset() { lock.withLock { invocations = 0 } }
    func hook(_: URL) throws {
        let fail = lock.withLock {
            invocations += 1
            return shouldThrow
        }
        if fail { throw FakeEngine.Failure() }
    }
}
