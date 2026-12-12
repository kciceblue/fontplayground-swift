import CoreText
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
        #expect(fractions.contains { $0 > 0 && $0 < 1 })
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
        #expect(await log.values.contains { $0.1.activity == .refreshing(.init(filesDone: 0, filesTotal: 7)) })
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
        let store = await f.store()
        let snapshot = try await store.refresh(.incremental)
        #expect(
            snapshot.issues.contains(.unreadable(path: locked.path, code: "io_error", message: "Permission denied.")))
        #expect(!snapshot.issues.contains(.skipped(path: locked.path, reason: .unsupportedFormat)))
        #expect(snapshot.issues.contains(.skipped(path: short.path, reason: .unsupportedFormat)))
        #expect(snapshot.counts.unreadableFiles == 1 && snapshot.counts.skippedFiles == 1)
        #expect(await f.engine.calls == [[good.path]])
        #expect(chmod(locked.path, 0o600) == 0)
        #expect(try await store.noteInstalled(locked).counts.unreadableFiles == 0)
        #expect(chmod(locked.path, 0) == 0)
        #expect(try await store.refresh(.full).counts.unreadableFiles == 1)
        try FileManager.default.removeItem(at: locked)
        #expect(await store.noteRemoved(locked).counts.unreadableFiles == 0)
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
    @Test func progressTicksCarryCompletedBatchesAndRevisionsFollowTheFaces() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        for i in 0..<100 { _ = try f.stub(String(format: "%03d.ttf", i)) }
        await f.engine.setDelay(.milliseconds(60))
        var config = f.configuration
        config.maxConcurrentScans = 1
        let store = await f.store(config: config), log = SnapshotLog(), stream = await store.snapshots()
        let reader = Task { for await snapshot in stream { await log.record(snapshot) } }; defer { reader.cancel() }

        let first = try await store.refresh(.incremental)
        try await eventually { await log.values.last?.1.generation == first.generation }
        #expect(first.faces.count == 100 && first.isComplete)
        // Rows follow a running scan: a tick shows the batches done so far, not the empty catalog it started from.
        let ticks = await log.values.map(\.1).filter {
            if case .refreshing(let progress) = $0.activity { return progress.filesDone > 0 }; return false
        }
        #expect(ticks.contains { !$0.faces.isEmpty && $0.faces.count < 100 })
        #expect(zip(ticks, ticks.dropFirst()).allSatisfy { $0.faces.count <= $1.faces.count })

        // A rescan that finds nothing new publishes the same faces under the same revision, so AppModel skips them.
        await f.engine.setDelay(.zero)
        let builds = await store.snapshotBuildCount
        let second = try await store.refresh(.incremental)
        try await eventually { await log.values.last?.1.generation == second.generation }
        #expect(await store.snapshotBuildCount == builds + 1)
        #expect(second.faces == first.faces && second.facesRevision == first.facesRevision)

        _ = try f.stub("extra.ttf")
        let third = try await store.refresh(.incremental)
        try await eventually { await log.values.last?.1.generation == third.generation }
        #expect(third.faces.count == 101 && third.facesRevision > second.facesRevision)

        // One revision always means one face list, and a new list always gets a new revision.
        let published = await log.values.map(\.1)
        for (a, b) in zip(published, published.dropFirst()) {
            #expect(a.facesRevision <= b.facesRevision)
            #expect((a.faces == b.faces) == (a.facesRevision == b.facesRevision))
        }
    }
    @Test func failedRefreshRestoresThePreviousFacesUnderANewRevision() async throws {
        // Codex review of #33: the restored faces once reused the revision of a tick published during the refresh,
        // so AppModel kept showing the tick's faces.
        let f = try CatalogFixture(); defer { f.cleanup() }
        _ = try f.stub("A.ttf"); _ = try f.stub("B.ttf")
        var config = f.configuration
        config.batchMaxFiles = 1; config.maxConcurrentScans = 1; config.publishInterval = .zero
        await f.engine.blockScan(1)
        let store = await f.store(config: config), log = SnapshotLog(), stream = await store.snapshots()
        let reader = Task { for await snapshot in stream { await log.record(snapshot) } }; defer { reader.cancel() }
        let task = Task { try await store.refresh(.incremental) }
        try await eventually { await log.values.contains { $0.1.faces.count == 1 } }
        let lastTick = await log.values.last { $0.1.faces.count == 1 }?.1
        let tick = try #require(lastTick)
        await f.engine.setThrowAtStart(EngineError.launchFailed("x"))
        await f.engine.release()
        await #expect(throws: CatalogError.self) { try await task.value }
        let restored = await store.currentSnapshot()
        #expect(restored.faces.isEmpty && restored.activity == .idle)
        #expect(restored.facesRevision > tick.facesRevision)
    }
    @Test func cancelledRefreshPublishesCompletedBatchesUnderANewRevision() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        _ = try f.stub("A.ttf"); _ = try f.stub("B.ttf"); _ = try f.stub("C.ttf")
        var config = f.configuration
        config.batchMaxFiles = 1; config.maxConcurrentScans = 1; config.publishInterval = .seconds(60)
        await f.engine.blockScan(2)
        let store = await f.store(config: config)
        let task = Task { try await store.refresh(.incremental) }
        try await eventually { await f.engine.calls.count == 3 }
        // No tick is due within 60 s, so the faces are published first by the cancellation's build.
        #expect(await store.currentSnapshot().faces.isEmpty)
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await task.value }
        let snapshot = await store.currentSnapshot()
        #expect(!snapshot.isComplete && snapshot.activity == .idle)
        #expect(snapshot.faces.count == 2 && snapshot.facesRevision == 1)
    }
    @Test func finalBatchCompletesWithoutSleepAndBuildsSnapshotOnce() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        for i in 0..<5 { _ = try f.stub("F\(i).ttf") }
        var config = f.configuration
        config.publishInterval = .seconds(5)
        let store = await f.store(config: config)
        let start = ContinuousClock.now
        let snapshot = try await store.refresh(.incremental)
        let elapsed = start.duration(to: .now)
        #expect(snapshot.faces.count == 5 && snapshot.isComplete)
        #expect(elapsed < .seconds(1))
        #expect(await store.snapshotBuildCount == 1)
    }
    @Test func incrementalInstallUpdatesMissingAndReplacedRegistryIdentities() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = f.fonts.appendingPathComponent("A.ttf")
        f.registry.faces = [.init(postscriptName: "Stub-A", path: file.path, priority: 100, enabled: false)]
        let store = await f.store()
        _ = try await store.refresh(.incremental)
        _ = try f.stub("A.ttf")
        let added = try await store.noteInstalled(file)
        #expect(added.counts.disabledFaces == 1)
        #expect(added.counts.unreadableFiles == 0)
        try FileManager.default.moveItem(at: file, to: f.root.appendingPathComponent("old.ttf"))
        _ = try f.stub("A.ttf", bytes: Data([0, 1, 0, 0, 1, 2]))
        let replaced = try await store.noteInstalled(file)
        #expect(replaced.counts.disabledFaces == 1)
        try FileManager.default.removeItem(at: file)
        let removed = await store.noteRemoved(file)
        #expect(removed.counts.disabledUnlocated == 1)
        _ = try f.stub("A.ttf")
        #expect(try await store.noteInstalled(file).counts.disabledFaces == 1)
    }
    @Test func replacingWalkedPathDropsWinningRegistrySymlinkAndUpdatesItsDisabledState() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("A.ttf")
        let alias = f.root.appendingPathComponent("A.ttf")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        f.registry.files = [.init(path: alias.path, postscriptNames: ["Stub-A"])]
        f.registry.faces = [.init(postscriptName: "Stub-A", path: alias.path, priority: 100, enabled: false)]
        let store = await f.store()
        let first = try await store.refresh(.incremental)
        #expect(first.faces.map(\.path) == [alias.path])
        try FileManager.default.moveItem(at: file, to: f.root.appendingPathComponent("original.ttf"))
        _ = try f.stub("A.ttf")
        let installed = try await store.noteInstalled(file)
        #expect(installed.faces.map(\.path) == [file.path])
        #expect(installed.counts.files == 1 && installed.counts.disabledFaces == 1)
        #expect(await store.retainedPaths == [file.path])
        #expect(try f.entries()[alias.path] == nil)
        _ = try await store.refresh(.incremental)
        try FileManager.default.removeItem(at: file)
        let removed = await store.noteRemoved(file)
        #expect(removed.faces.isEmpty && removed.counts.disabledUnlocated == 1)
    }
    @Test(arguments: [false, true]) func vanishedDuringLaterWalkCannotHitCache(registered: Bool) async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("sub/A.ttf")
        let later = f.root.appendingPathComponent("Later")
        let trigger = try f.stub("trigger.txt", in: later)
        if registered {
            f.registry.files = [.init(path: file.path, postscriptNames: ["Stub-A"])]
            f.registry.faces = [.init(postscriptName: "Stub-A", path: file.path, priority: 100, enabled: false)]
        }
        let store = await f.store()
        await store.setExtraFolders([f.fonts, later])
        #expect(try await store.refresh(.incremental).counts.files == 1)
        await store.setStatPath { path in
            if path == trigger.path { try? FileManager.default.removeItem(at: file) }
            return FolderWalker.defaultStat(path)
        }
        let result = try await store.refresh(.incremental)
        #expect(result.isComplete && result.faces.isEmpty)
        #expect(result.counts.files == 0 && result.counts.unreadableFiles == 1)
        #expect(result.issues.contains(.unreadable(path: file.path, code: "not_found", message: "File not found.")))
        #expect(try f.entries()[file.path] == nil)
    }
    @Test func inPlaceWriteDuringLaterWalkRescansBeforeCacheReuse() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("A.ttf")
        let later = f.root.appendingPathComponent("Later")
        let trigger = try f.stub("trigger.txt", in: later)
        let store = await f.store()
        await store.setExtraFolders([f.fonts, later])
        _ = try await store.refresh(.incremental)
        await f.engine.resetCalls()
        let parent = DiscoveredFileStamp(f.fonts.path)
        await store.setStatPath { path in
            if path == trigger.path {
                // Simulate another app rewriting the existing inode during a long walk.
                do { try Data([0, 1, 0, 0, 1]).write(to: file) } catch { Issue.record(error) }
            }
            return FolderWalker.defaultStat(path)
        }
        let refreshed = try await store.refresh(.incremental)
        #expect(DiscoveredFileStamp(f.fonts.path) == parent)
        #expect(await f.engine.calls == [[file.path]])
        #expect(refreshed.faces.first?.size == 5)
    }

    @Test func vanishedExternalTargetCannotHitCacheThroughSymlink() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let target = try f.stub("original.ttf", in: f.root)
        let link = f.fonts.appendingPathComponent("Alias.ttf")
        try FileManager.default.createDirectory(at: f.fonts, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let later = f.root.appendingPathComponent("Later")
        let trigger = try f.stub("trigger.txt", in: later)
        let store = await f.store()
        await store.setExtraFolders([f.fonts, later])
        #expect(try await store.refresh(.incremental).counts.files == 1)
        await store.setStatPath { path in
            if path == trigger.path { try? FileManager.default.removeItem(at: target) }
            return FolderWalker.defaultStat(path)
        }
        let refreshed = try await store.refresh(.incremental)
        #expect(refreshed.faces.isEmpty && refreshed.counts.unreadableFiles == 1)
        #expect(refreshed.issues.contains(.unreadable(path: link.path, code: "not_found", message: "File not found.")))
    }

    @Test func retargetingWinningAliasPreservesTheWalkedOriginal() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let alias = f.root.appendingPathComponent("A.ttf")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: a)
        f.registry.files = [.init(path: alias.path, postscriptNames: ["Stub-A"])]
        // The engine reports target size, while URL resource values can report symlink length.
        var linked = FakeEngine.face(a.path)
        linked.path = alias.path
        await f.engine.script([linked], path: alias.path)
        let store = await f.store()
        let first = try await store.refresh(.incremental)
        #expect(first.face(postscriptName: "Stub-A")?.path == alias.path)
        await f.engine.resetCalls()
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: b)
        let result = try await store.noteInstalled(b)
        #expect(result.face(postscriptName: "Stub-A")?.path == a.path)
        #expect(result.face(postscriptName: "Stub-B")?.path == b.path)
        #expect(await f.engine.calls == [[a.path]])
        #expect(await store.retainedPaths == [a.path, b.path])
        let cachedPaths = try Set(f.entries().keys)
        #expect(cachedPaths == [a.path, b.path])
    }

    @Test func retargetingWalkedSymlinkRescansModifiedSurvivorBeforeQueuedRefresh() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let b = try f.stub("B.ttf"), c = try f.stub("C.ttf")
        let a = f.fonts.appendingPathComponent("A.ttf")
        try FileManager.default.createSymbolicLink(at: a, withDestinationURL: b)
        let store = await f.store()
        let first = try await store.refresh(.incremental)
        #expect(first.counts.files == 2)
        try FileManager.default.removeItem(at: a)
        try FileManager.default.createSymbolicLink(at: a, withDestinationURL: c)
        // Simulate an in-place edit that preserves B's inode.
        try Data([0, 1, 0, 0, 7]).write(to: b)
        await f.engine.resetCalls()
        await f.engine.blockNextScan()
        let note = Task { try await store.noteInstalled(c) }
        try await eventually { await f.engine.calls == [[b.path]] }
        let refresh = Task { try await store.refresh(.incremental) }
        try await eventually { await store.queuedRefreshCount == 1 }
        #expect(await store.refreshCount == 1)
        await f.engine.release()
        let installed = try await note.value
        #expect(installed.counts.files == 2 && installed.face(postscriptName: "Stub-B")?.size == 5)
        #expect(Set(installed.faces.map(\.path)) == [b.path, c.path])
        let final = try await refresh.value
        #expect(final.counts.files == 2 && final.counts.duplicateFaces == 0)
        #expect(final.generation > installed.generation)
        #expect(await store.refreshCount == 2)
    }

    @Test(arguments: [false, true])
    func missingReplacementStillRetiresConfirmedCopiesUnlessCancelled(cancel: Bool) async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let old = try f.stub("A.ttf"), second = try f.stub("B.ttf")
        let survivor = f.fonts.appendingPathComponent("C.ttf")
        try FileManager.default.linkItem(at: old, to: survivor)
        f.registry.files = [old, second].map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        _ = try await store.refresh(.full)
        let new = try f.stub("New.ttf")
        for file in [old, second, new] { try FileManager.default.removeItem(at: file) }
        let counter = StoreStatCounter()
        await store.setStatPath { counter.stat($0) }
        await f.engine.blockNextScan()
        let note = Task { try await store.noteInstalled(new, replacing: [old, second]) }
        try await eventually { await f.engine.calls.last == [survivor.path] }
        if cancel {
            let probes = counter.count(for: survivor.path)
            note.cancel()
            await #expect(throws: CancellationError.self) { try await note.value }
            #expect(counter.count(for: survivor.path) == probes)
            #expect(await store.retainedPaths == [old.path, second.path])
            #expect(try Set(f.entries().keys) == [old.path, second.path])
        } else {
            await f.engine.release()
            do {
                _ = try await note.value
                Issue.record("Expected a missing installation error")
            } catch let error as CocoaError {
                #expect(error.code == .fileNoSuchFile)
            }
            let current = await store.currentSnapshot()
            #expect(current.faces.map(\.path) == [survivor.path] && current.issues.isEmpty)
            #expect(try Set(f.entries().keys) == [survivor.path])
        }
    }

    @Test func collidingReplacementStillRetiresTheTrashedCopy() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let live = try f.stub("Café.ttf"), old = try f.stub("Old.ttf")
        let new = try f.stub("New.ttf", in: f.root)
        let other =
            live.path.utf8.elementsEqual(live.path.precomposedStringWithCanonicalMapping.utf8)
            ? live.path.decomposedStringWithCanonicalMapping : live.path.precomposedStringWithCanonicalMapping
        let url = try #require(URL(string: "file://" + other))
        let store = await f.store()
        _ = try await store.refresh(.full)
        try FileManager.default.removeItem(at: old)
        await store.setStatPath { path in
            if path.utf8.elementsEqual(other.utf8) { return FolderWalker.defaultStat(new.path) }
            return FolderWalker.defaultStat(path)
        }
        do {
            _ = try await store.noteInstalled(url, replacing: [old])
            Issue.record("Expected a path collision")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteFileExists)
        }
        let current = await store.currentSnapshot()
        #expect(current.faces.map(\.path) == [live.path] && current.issues.isEmpty)
        #expect(try Set(f.entries().keys) == [live.path])
    }

    @Test func replacementUsesTheParentVolumesCaseSensitivity() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let old = try f.stub("Font.ttf"), alias = f.fonts.appendingPathComponent("font.ttf")
        let volume = try f.fonts.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let sensitive = try #require(volume.volumeSupportsCaseSensitiveNames as Bool?)
        if sensitive { try FileManager.default.linkItem(at: old, to: alias) }
        f.registry.files = [.init(path: alias.path, postscriptNames: [])]
        let store = await f.store()
        _ = try await store.refresh(.full)
        let new = try f.stub("New.ttf")
        try FileManager.default.removeItem(at: old)
        if sensitive { try FileManager.default.removeItem(at: alias) }
        let result = try await store.noteInstalled(new, replacing: [old])
        #expect(result.faces.map(\.path) == [new.path])
        if sensitive {
            #expect(result.issues == [FontDiscovery.discoveryFailure(alias.path, status: -1, errno: ENOENT)])
        } else {
            #expect(result.issues.isEmpty)
        }
    }

    @Test func confirmedReplacementOnlyRetiresTheIntendedMissingPath() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("Old.ttf"), other = try f.stub("Other.ttf")
        f.registry.files = [a, other].map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        _ = try await store.refresh(.full)
        let new = try f.stub("New.ttf")
        for url in [a, other] { try FileManager.default.removeItem(at: url) }
        let updated = try await store.noteInstalled(new, replacing: [a])
        #expect(updated.faces.map(\.path) == [new.path])
        #expect(updated.issues == [FontDiscovery.discoveryFailure(other.path, status: -1, errno: ENOENT)])
        let repeated = try await store.noteInstalled(new)
        #expect(repeated.issues == updated.issues)
    }

    @Test(arguments: [false, true])
    func installationRetiresEveryConfirmedCopyAndItsDirectoryAliases(interveningRefresh: Bool) async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let folder = f.root.appendingPathComponent("Linked")
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: f.fonts)
        f.registry.files = [a, b].map {
            .init(path: folder.appendingPathComponent($0.lastPathComponent).path, postscriptNames: [])
        }
        let store = await f.store()
        _ = try await store.refresh(.full)
        let new = try f.stub("New.ttf")
        for file in [a, b] { try FileManager.default.removeItem(at: file) }
        if interveningRefresh {
            #expect(try await store.refresh(.full).counts.unreadableFiles == 2)
        }
        let snapshot = try await store.noteInstalled(new, replacing: [a, b])
        #expect(snapshot.faces.map(\.path) == [new.path] && snapshot.issues.isEmpty)
        #expect(try await store.noteInstalled(new).issues.isEmpty)
    }

    @Test func cancelledRecoveryPreservesAConfirmedFormatSkip() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        f.registry.files = [a, b].map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try Data("unsupported".utf8).write(to: a)
        try Data([0, 1, 0, 0, 3]).write(to: b)
        await f.engine.blockScan(1)
        try await eventually { await f.engine.calls.last == [b.path] }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        let snapshot = await store.currentSnapshot()
        #expect(snapshot.issues.contains(.skipped(path: a.path, reason: .unsupportedFormat)))
        #expect(snapshot.counts.skippedFiles == 1)
    }

    @Test func cancellationRetiresSecondaryLinksFromDeselectedFolders() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), folder = f.root.appendingPathComponent("Extra")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let link = folder.appendingPathComponent("Other.ttf")
        try FileManager.default.linkItem(at: a, to: link)
        let store = await f.store()
        await store.setExtraFolders([f.fonts, folder])
        _ = try await store.refresh(.full)
        await store.setExtraFolders([f.fonts])
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 2 }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        try FileManager.default.removeItem(at: a)
        let removed = await store.noteRemoved(a)
        #expect(removed.faces.isEmpty && removed.counts.unreadableFiles == 0)
        #expect(await f.engine.calls.count == 2)
    }

    @Test func cancellationNeverRecoversAWinnerOutsideTheSelectedRoots() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), folder = f.root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let b = folder.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        let store = await f.store()
        await store.setExtraFolders([f.fonts, folder])
        _ = try await store.refresh(.full)
        await store.setExtraFolders([folder])
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 2 }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        _ = try await store.noteInstalled(b)
        try FileManager.default.removeItem(at: b)
        let removed = await store.noteRemoved(b)
        #expect(removed.faces.isEmpty)
        #expect(await f.engine.calls.last == [b.path])
    }

    @Test func failedSurvivorReadKeepsTheSpecificFileError() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("A.ttf")
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try Data([0, 1, 0, 0, 4]).write(to: file)
        #expect(chmod(file.path, 0) == 0); defer { chmod(file.path, 0o600) }
        await f.engine.release()
        let result = try await pending.value
        #expect(result.issues == [FontDiscovery.discoveryFailure(file.path, status: -1, errno: EACCES)])
    }

    @Test func cancellationRevalidatesSkippedAliasesBeforeInvalidatingCachedFaces() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf", bytes: Data("unsupported".utf8)), b = try f.stub("B.ttf")
        let backup = f.root.appendingPathComponent("Original.ttf")
        let store = await f.store()
        _ = try await store.refresh(.full)
        try FileManager.default.moveItem(at: b, to: backup)
        try FileManager.default.linkItem(at: a, to: b)
        _ = try f.stub("Other.ttf")
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 2 }
        try FileManager.default.removeItem(at: b)
        try FileManager.default.moveItem(at: backup, to: b)
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(try Set(f.entries().keys) == [b.path])
        #expect(await store.retainedPaths == [b.path])
    }

    @Test func cancelledProbeFailureNeedsASuccessfulReadToClear() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("Locked.ttf")
        let store = await f.store()
        _ = try await store.refresh(.full)
        #expect(chmod(file.path, 0) == 0); defer { chmod(file.path, 0o600) }
        _ = try f.stub("Other.ttf")
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 2 }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        let snapshot = await store.currentSnapshot()
        #expect(snapshot.issues.contains(FontDiscovery.discoveryFailure(file.path, status: -1, errno: EACCES)))
        #expect(try f.entries()[file.path] == nil)
        #expect(chmod(file.path, 0o600) == 0)
        #expect(try await store.noteInstalled(file).counts.unreadableFiles == 0)
        #expect(await f.engine.calls.last == [file.path])
    }

    @Test func cancelledRecoveryIncludesOriginallyUnsupportedGroups() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf", bytes: Data("invalid".utf8))
        let b = try f.stub("B.ttf", bytes: Data("invalid".utf8))
        let other = try f.stub("C.ttf")
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls == [[other.path]] }
        for path in [a, b] { try Data([0, 1, 0, 0, 7]).write(to: path) }
        await f.engine.blockScan(2)
        try await eventually { await f.engine.calls.count == 3 }
        let recovered = await f.engine.calls[1][0]
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        let result = await store.currentSnapshot()
        #expect(Set(result.faces.map(\.path)) == [other.path, recovered])
        #expect(try Set(f.entries().keys) == [other.path, recovered])
    }

    @Test func cancelledDiscoveryFailureSupersedesRetainedHelperError() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let bad = try f.stub("Bad.ttf")
        await f.engine.setFailures([bad.path])
        let store = await f.store()
        let first = try await store.refresh(.full)
        #expect(
            first.issues.contains {
                if case .unreadable(bad.path, "helper_failed", _) = $0 { return true }
                return false
            })
        #expect(chmod(bad.path, 0) == 0); defer { chmod(bad.path, 0o600) }
        let other = try f.stub("Other.ttf")
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.last == [other.path] }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        let result = await store.currentSnapshot()
        #expect(result.counts.unreadableFiles == 1)
        #expect(result.issues == [FontDiscovery.discoveryFailure(bad.path, status: -1, errno: EACCES)])
    }

    @Test func cancelledDiscoveryTracksADivergedNewHardLink() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf")
        let store = await f.store()
        _ = try await store.refresh(.full)
        try FileManager.default.linkItem(at: a, to: b)
        let other = try f.stub("Other.ttf")
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.incremental) }
        try await eventually { await f.engine.calls.last == [other.path] }
        try Data([0, 1, 0, 0, 3]).write(to: b, options: .atomic)
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        let issue = FontDiscovery.discoveryFailure(b.path, status: -1, errno: EAGAIN)
        #expect(await store.currentSnapshot().issues == [issue])
        #expect(try await store.noteInstalled(other).issues == [issue])
        #expect(try await store.noteInstalled(b).issues.isEmpty)
    }

    @Test(arguments: [false, true])
    func vanishedFormatSkipCannotReviveOldFacesWhenTheFileReturns(duringRecovery: Bool) async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let old = try f.stub("A.ttf")
        let date = Date(timeIntervalSince1970: 12345)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: old.path)
        let store = await f.store()
        _ = try await store.refresh(.full)
        let size = try Data(contentsOf: old).count
        try Data(repeating: 1, count: size).write(to: old, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: old.path)
        let other = try f.stub("Other.ttf"), away = f.root.appendingPathComponent("Away.ttf")
        let registered = f.root.appendingPathComponent("Registered.ttf")
        if duringRecovery {
            try FileManager.default.linkItem(at: old, to: registered)
            f.registry.files = [.init(path: registered.path, postscriptNames: [])]
        }
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.last == [other.path] }
        try FileManager.default.moveItem(at: old, to: away)
        if duringRecovery {
            try FileManager.default.removeItem(at: registered)
            try Data([0, 1, 0, 0, 4]).write(to: other)
            await f.engine.blockScan(2)
            try await eventually { await f.engine.calls.count == 3 }
        }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(try f.entries()[old.path] == nil)
        #expect(await store.currentSnapshot().faces.isEmpty)
        try FileManager.default.moveItem(at: away, to: old)
        f.registry.files = []
        let result = try await store.refresh(.incremental)
        #expect(result.faces.map(\.path) == [other.path])
        #expect(result.issues == [.skipped(path: old.path, reason: .unsupportedFormat)])
    }

    enum FormatWinner: CaseIterable, Sendable { case walked, registered, removedDuringScan }
    @Test(arguments: FormatWinner.allCases)
    func cancelledFormatSkipSupersedesOldFaceAndSurvivesAnUnrelatedInstall(_ source: FormatWinner) async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let old = try f.stub("A.ttf")
        let date = Date(timeIntervalSince1970: 12345)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: old.path)
        let size = try Data(contentsOf: old).count
        let store = await f.store()
        _ = try await store.refresh(.full)
        try Data(repeating: 1, count: size).write(to: old, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: old.path)
        let winner = source == .walked ? old : f.root.appendingPathComponent("Registry.ttf")
        if source != .walked {
            try FileManager.default.linkItem(at: old, to: winner)
            f.registry.files = [.init(path: winner.path, postscriptNames: [])]
        }
        let other = try f.stub("Other.ttf")
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 2 }
        if source == .removedDuringScan { try FileManager.default.removeItem(at: winner) }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        let partial = await store.currentSnapshot()
        #expect(partial.faces.isEmpty && partial.counts.skippedFiles == 1)
        #expect(try f.entries()[old.path] == nil)
        let installed = try await store.noteInstalled(other)
        #expect(installed.faces.map(\.path) == [other.path])
        if source == .removedDuringScan {
            #expect(installed.issues.contains(.skipped(path: old.path, reason: .unsupportedFormat)))
            #expect(installed.issues.contains(FontDiscovery.discoveryFailure(winner.path, status: -1, errno: ENOENT)))
        } else {
            #expect(installed.issues == [.skipped(path: winner.path, reason: .unsupportedFormat)])
        }
        let warm = try await store.refresh(.incremental)
        #expect(warm.faces.map(\.path) == [other.path] && warm.counts.skippedFiles == 1)
    }

    @Test func native7CancellingANoteOnlyStopsItsOwnHelper() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let store = await f.store()
        await f.engine.blockNextScan()
        let running = Task { try await store.noteInstalled(a) }
        try await eventually { await f.engine.calls == [[a.path]] }
        let queued = Task { try await store.noteInstalled(b) }
        queued.cancel()
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(await f.engine.cancelled.isEmpty)
        running.cancel()
        try await eventually { await f.engine.cancelled == [0] }
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(await store.retainedPaths.isEmpty)
        let next = try await store.noteInstalled(b)
        #expect(next.faces.map(\.path) == [b.path])
    }

    @Test func cancelledVanishedReplacementDoesNotRestoreStalePreviousInode() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf")
        var config = f.configuration
        config.batchMaxFiles = 1; config.maxConcurrentScans = 1
        let store = await f.store(config: config)
        _ = try await store.refresh(.full)
        try Data([0, 1, 0, 0, 3]).write(to: a, options: .atomic)
        let b = try f.stub("B.ttf")
        await f.engine.resetCalls()
        await f.engine.blockScan(1)
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls == [[a.path], [b.path]] }
        try FileManager.default.removeItem(at: a)
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        let current = await store.currentSnapshot()
        #expect(current.faces.isEmpty && current.counts.unreadableFiles == 1)
        #expect(await store.retainedPaths.isEmpty)
    }

    @Test func changedWalkedAliasOfSkippedFontIsReportedAfterScan() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf", bytes: Data("unsupported".utf8)), b = f.fonts.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        _ = try f.stub("Other.ttf")
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try Data([0, 1, 0, 0, 4]).write(to: b, options: .atomic)
        await f.engine.release()
        let current = try await pending.value
        #expect(current.counts.skippedFiles == 1 && current.counts.unreadableFiles == 1)
        let recovered = try await store.noteInstalled(b)
        #expect(recovered.counts.skippedFiles == 1 && recovered.counts.unreadableFiles == 0)
    }

    @Test func native7ShutdownCancelsAndJoinsInstallerScansAndRejectsQueuedNotes() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let store = await f.store()
        await f.engine.blockNextScan()
        let installing = Task { try await store.noteInstalled(a) }
        try await eventually { await f.engine.calls == [[a.path]] }
        let queued = Task { try await store.noteInstalled(b) }
        let catalog: any FontCataloging = store
        await catalog.shutdown()
        await #expect(throws: CancellationError.self) { try await installing.value }
        await #expect(throws: CancellationError.self) { try await queued.value }
        await #expect(throws: CancellationError.self) { try await catalog.refresh(.full) }
        try await eventually { await f.engine.cancelled == [0] }
        #expect(await f.engine.calls == [[a.path]])
        #expect(await store.retainedPaths.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.cache.appendingPathComponent("catalog-v1.json").path))
    }

    @Test func unsupportedAliasGroupSurvivesRemovalOfFirstSpelling() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf", bytes: Data("unsupported".utf8)), b = f.fonts.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        let store = await f.store()
        #expect(try await store.refresh(.full).counts.skippedFiles == 1)
        try FileManager.default.removeItem(at: a)
        let result = await store.noteRemoved(a)
        #expect(result.counts.skippedFiles == 1 && result.counts.files == 0)
        #expect(result.issues == [.skipped(path: b.path, reason: .unsupportedFormat)])
        #expect(await f.engine.calls.isEmpty)
    }

    @Test func cancelledDiscoveryDropsIssuesFromRemovedExtraFolders() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf")
        let store = await f.store()
        await store.setStatPath { path in
            path == a.path ? .failed(status: -1, errno: ENOENT) : FolderWalker.defaultStat(path)
        }
        #expect(try await store.refresh(.full).counts.unreadableFiles == 1)
        let other = f.root.appendingPathComponent("Other")
        _ = try f.stub("B.ttf", in: other)
        await store.setExtraFolders([other])
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(await store.currentSnapshot().counts.unreadableFiles == 0)
    }

    @Test func cancellingRefreshDoesNotCancelAnInstallationScan() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("A.ttf")
        let store = await f.store()
        await f.engine.blockNextScan()
        let install = Task { try await store.noteInstalled(file) }
        try await eventually { await f.engine.calls.count == 1 }
        let queued = Task { try await store.refresh(.incremental) }
        try await eventually { await store.queuedRefreshCount == 1 }
        await store.cancelRefresh()
        await f.engine.release()
        await #expect(throws: CancellationError.self) { try await queued.value }
        let result = try await install.value
        #expect(result.faces.map(\.path) == [file.path])
        #expect(result.counts.unreadableFiles == 0)
    }

    @Test func recoveredRegistryFileIsReportedUntilScanned() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        _ = try f.stub("A.ttf")
        let later = f.fonts.appendingPathComponent("B.ttf")
        f.registry.files = [.init(path: later.path, postscriptNames: ["Stub-B"])]
        let store = await f.store()
        await f.engine.blockNextScan()
        let refresh = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        _ = try f.stub("B.ttf")
        await f.engine.release()
        let first = try await refresh.value
        #expect(first.counts.unreadableFiles == 1 && first.face(postscriptName: "Stub-B") == nil)
        #expect(first.issues == [FontDiscovery.discoveryFailure(later.path, status: -1, errno: EAGAIN)])
        let installed = try await store.noteInstalled(later)
        #expect(installed.counts.unreadableFiles == 0 && installed.face(postscriptName: "Stub-B") != nil)
    }

    @Test func normalizationEquivalentInstallAndRemovalConsultTheLiveFile() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("Café.ttf")
        let other =
            file.path.utf8.elementsEqual(file.path.precomposedStringWithCanonicalMapping.utf8)
            ? file.path.decomposedStringWithCanonicalMapping : file.path.precomposedStringWithCanonicalMapping
        f.registry.files = [.init(path: other, postscriptNames: [])]
        let store = await f.store()
        let first = try await store.refresh(.full)
        #expect(first.counts.files == 1)
        try Data([0, 1, 0, 0, 3]).write(to: file, options: .atomic)
        let installed = try await store.noteInstalled(file)
        #expect(installed.faces.count == 1 && installed.faces.first?.size == 5)
        _ = try await store.refresh(.full)
        try FileManager.default.removeItem(at: file)
        let removed = await store.noteRemoved(file)
        #expect(removed.faces.isEmpty && removed.counts.files == 0)
    }

    @Test func successiveInstallationsKeepOriginalAliasOrderAndRevalidateAfterScan() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf"),
            c = f.fonts.appendingPathComponent("C.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        try FileManager.default.linkItem(at: a, to: c)
        let registryAlias = f.root.appendingPathComponent("Registered.ttf")
        try FileManager.default.createSymbolicLink(at: registryAlias, withDestinationURL: a)
        f.registry.files = [.init(path: a.path, postscriptNames: ["Stub-A"])]
        f.registry.faces = [.init(postscriptName: "Stub-A", path: registryAlias.path, priority: 1, enabled: false)]
        let store = await f.store()
        _ = try await store.refresh(.full)
        _ = try await store.noteInstalled(b)
        _ = try await store.noteInstalled(c)
        try FileManager.default.removeItem(at: c)
        await f.engine.resetCalls()
        await f.engine.blockNextScan()
        let note = Task { await store.noteRemoved(c) }
        try await eventually { await f.engine.calls.count == 1 }
        try FileManager.default.removeItem(at: registryAlias)
        await f.engine.release()
        let removed = await note.value
        #expect(removed.faces.map(\.path) == [a.path])
        #expect(removed.counts.disabledFaces == 0 && removed.counts.disabledUnlocated == 1)
        #expect(removed.counts.unreadableFiles == 1)
    }

    @Test func recoveredRegistryHardLinkSurvivesRemovalOfWalkedPath() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf")
        let alias = f.root.appendingPathComponent("Recovered.ttf")
        f.registry.files = [.init(path: alias.path, postscriptNames: [])]
        let store = await f.store()
        #expect(try await store.refresh(.full).counts.unreadableFiles == 1)
        try FileManager.default.linkItem(at: a, to: alias)
        #expect(try await store.noteInstalled(a).counts.unreadableFiles == 0)
        try FileManager.default.removeItem(at: a)
        let snapshot = await store.noteRemoved(a)
        #expect(snapshot.faces.map(\.path) == [alias.path])
    }

    @Test func replacementDuringSurvivorScanTriesNextOriginalIdentity() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf"),
            c = f.fonts.appendingPathComponent("C.ttf")
        for other in [b, c] { try FileManager.default.linkItem(at: a, to: other) }
        let store = await f.store()
        _ = try await store.refresh(.full)
        try FileManager.default.removeItem(at: a)
        await f.engine.resetCalls()
        await f.engine.blockNextScan()
        let note = Task { await store.noteRemoved(a) }
        try await eventually { await f.engine.calls == [[b.path]] }
        try Data([0, 1, 0, 0, 5]).write(to: b, options: .atomic)
        await f.engine.release()
        let snapshot = await note.value
        #expect(await f.engine.calls == [[b.path], [c.path]])
        #expect(snapshot.faces.map(\.path) == [c.path])
        #expect(snapshot.counts.unreadableFiles == 1)
        #expect(try f.entries()[b.path] == nil)
        let recovered = try await store.noteInstalled(b)
        #expect(recovered.counts.unreadableFiles == 0 && recovered.counts.files == 2)
    }

    @Test func renameOverAnExistingWinnerRecoversTheMovedFont() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let store = await f.store()
        _ = try await store.refresh(.full)
        try FileManager.default.removeItem(at: b)
        try FileManager.default.moveItem(at: a, to: b)
        let moved = await store.noteRemoved(a)
        #expect(moved.counts.files == 1 && moved.faces.map(\.path) == [b.path])
        #expect(moved.counts.unreadableFiles == 0)
        #expect(try Set(f.entries().keys) == [b.path])
    }

    @Test func recoveredWalkedAliasClearsItsIssueViaAnotherSpelling() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf"),
            c = f.fonts.appendingPathComponent("C.ttf")
        for link in [b, c] { try FileManager.default.linkItem(at: a, to: link) }
        let store = await f.store()
        _ = try await store.refresh(.full)
        for link in [a, b] { try FileManager.default.removeItem(at: link) }
        #expect(await store.noteRemoved(a).counts.unreadableFiles == 1)
        try FileManager.default.linkItem(at: c, to: b)
        let recovered = try await store.noteInstalled(c)
        #expect(recovered.counts.files == 1 && recovered.counts.unreadableFiles == 0)
    }

    @Test func cancelledCompletedAliasCannotDisplaceLiveEarlierSpelling() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("A.ttf"), alias = f.root.appendingPathComponent("Alias.ttf")
        var config = f.configuration
        config.batchMaxFiles = 1; config.maxConcurrentScans = 1
        let store = await f.store(config: config)
        _ = try await store.refresh(.full)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        f.registry.files = [.init(path: alias.path, postscriptNames: [])]
        let other = try f.stub("B.ttf")
        await f.engine.resetCalls()
        await f.engine.blockScan(1)
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls == [[alias.path], [other.path]] }
        try FileManager.default.removeItem(at: alias)
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        let current = await store.currentSnapshot()
        #expect(current.faces.map(\.path) == [file.path] && current.counts.unreadableFiles == 1)
        #expect(try Set(f.entries().keys) == [file.path])
    }

    @Test func remainingWalkedAliasesAreRecheckedAfterSurvivorScan() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf"),
            c = f.fonts.appendingPathComponent("C.ttf")
        for link in [b, c] { try FileManager.default.linkItem(at: a, to: link) }
        let store = await f.store()
        _ = try await store.refresh(.full)
        try FileManager.default.removeItem(at: a)
        await f.engine.blockNextScan()
        let pending = Task { await store.noteRemoved(a) }
        try await eventually { await f.engine.calls.last == [b.path] }
        try FileManager.default.removeItem(at: c)
        await f.engine.release()
        let current = await pending.value
        #expect(current.faces.map(\.path) == [b.path])
        #expect(current.issues.contains(FontDiscovery.discoveryFailure(c.path, status: -1, errno: ENOENT)))
    }

    @Test func disappearingUnsupportedFileReportsCurrentFailureInsteadOfOldSkip() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let bad = try f.stub("Bad.ttf", bytes: Data("invalid".utf8))
        _ = try f.stub("Good.ttf")
        f.registry.files = [.init(path: bad.path, postscriptNames: [])]
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try FileManager.default.removeItem(at: bad)
        await f.engine.release()
        let current = try await pending.value
        #expect(current.counts.skippedFiles == 0 && current.counts.unreadableFiles == 1)
        #expect(current.issues.contains(FontDiscovery.discoveryFailure(bad.path, status: -1, errno: ENOENT)))
    }

    @Test func failedInitialFormatProbeScansTheSurvivingSpelling() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("A.ttf"), missing = f.root.appendingPathComponent("Missing.ttf")
        f.registry.files = [.init(path: missing.path, postscriptNames: [])]
        let store = await f.store()
        // Simulate the registered link vanishing between discovery and open.
        await store.setStatPath { path in
            FolderWalker.defaultStat(path == missing.path ? file.path : path)
        }
        let result = try await store.refresh(.full)
        #expect(result.faces.map(\.path) == [file.path])
        #expect(result.issues == [FontDiscovery.discoveryFailure(missing.path, status: -1, errno: ENOENT)])
        #expect(try Set(f.entries().keys) == [file.path])
        await store.setStatPath { FolderWalker.defaultStat($0) }
        let removed = await store.noteRemoved(missing)
        #expect(removed.faces.map(\.path) == [file.path] && removed.issues.isEmpty)
        #expect(await f.engine.calls == [[file.path]])
    }

    @Test(arguments: [false, true])
    func survivorMovingDuringAnEarlierScanUsesItsNewKnownSpelling(replaceWinner: Bool) async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let moved = f.root.appendingPathComponent("Moved.ttf")
        if replaceWinner { _ = try f.stub("Moved.ttf", in: f.root) }
        let links = [a, b].map { f.root.appendingPathComponent($0.lastPathComponent) }
        for (link, file) in zip(links, [a, b]) {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        }
        f.registry.files = (links + [moved]).map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        for link in links { try FileManager.default.removeItem(at: link) }
        await f.engine.blockScan(1)
        try await eventually { await f.engine.calls.last == [a.path] }
        if replaceWinner { try FileManager.default.removeItem(at: moved) }
        try FileManager.default.moveItem(at: b, to: moved)
        await f.engine.release()
        let result = try await pending.value
        #expect(Set(result.faces.map(\.path)) == [a.path, moved.path])
        #expect(await f.engine.calls.dropFirst() == [[a.path], [moved.path]])
        #expect(try Set(f.entries().keys) == [a.path, moved.path])
        #expect(result.issues.contains(FontDiscovery.discoveryFailure(b.path, status: -1, errno: ENOENT)))
    }

    @Test func recoveryDoesNotProbeEveryUnrelatedFontForEachSurvivor() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let unrelated = try f.stub("Unrelated.ttf")
        let originals = try (0..<8).map { try f.stub("File\($0).ttf") }
        let links = originals.map { f.root.appendingPathComponent($0.lastPathComponent) }
        for (link, file) in zip(links, originals) {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        }
        f.registry.files = links.map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        let counter = StoreStatCounter()
        await store.setStatPath { counter.stat($0) }
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        let before = counter.count(for: unrelated.path)
        for link in links { try FileManager.default.removeItem(at: link) }
        await f.engine.release()
        let result = try await pending.value
        #expect(Set(result.faces.map(\.path)) == Set((originals + [unrelated]).map(\.path)))
        #expect(counter.count(for: unrelated.path) - before <= 2)
    }

    @Test func retargetedWalkedWinnerRemainsTrackedUnderItsNewIdentity() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let original = try f.stub("Original.ttf", in: f.root), b = try f.stub("B.ttf")
        let link = f.fonts.appendingPathComponent("A.ttf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.first?.contains(link.path) == true }
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: b)
        await f.engine.release()
        let result = try await pending.value
        #expect(result.faces.map(\.path) == [b.path] && result.issues.isEmpty)
        try FileManager.default.removeItem(at: link)
        let other = try f.stub("Other.ttf")
        let current = try await store.noteInstalled(other)
        #expect(current.issues == [FontDiscovery.discoveryFailure(link.path, status: -1, errno: ENOENT)])
    }

    @Test func recoveredWalkedAliasIsCheckedAgainAfterTheIssueClears() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        let store = await f.store()
        _ = try await store.refresh(.full)
        let other = try f.stub("Other.ttf")
        let missing = FontDiscovery.discoveryFailure(b.path, status: -1, errno: ENOENT)
        try FileManager.default.removeItem(at: b)
        #expect(try await store.noteInstalled(other).issues == [missing])
        _ = try f.stub("B.ttf")
        let changed = try await store.noteInstalled(other)
        #expect(changed.issues == [FontDiscovery.discoveryFailure(b.path, status: -1, errno: EAGAIN)])
        try FileManager.default.removeItem(at: b)
        try FileManager.default.linkItem(at: a, to: b)
        #expect(try await store.noteInstalled(other).issues.isEmpty)
        try FileManager.default.removeItem(at: b)
        #expect(try await store.noteInstalled(other).issues == [missing])
    }

    @Test func returnedRegistrationPrecedesALiveWalkedLinkDuringRecovery() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let first = f.root.appendingPathComponent("First.ttf")
        let second = f.root.appendingPathComponent("Second.ttf")
        let preferred = f.root.appendingPathComponent("Collection.ttc")
        try FileManager.default.createSymbolicLink(at: first, withDestinationURL: a)
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: b)
        f.registry.files = [first, second, preferred].map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        for link in [first, second] { try FileManager.default.removeItem(at: link) }
        await f.engine.blockScan(1)
        try await eventually { await f.engine.calls.last == [a.path] }
        try FileManager.default.linkItem(at: b, to: preferred)
        await f.engine.release()
        let final = try await pending.value
        #expect(Set(final.faces.map(\.path)) == [a.path, preferred.path])
        #expect(await f.engine.calls.dropFirst() == [[a.path], [preferred.path]])
        #expect(try Set(f.entries().keys) == [a.path, preferred.path])
    }

    @Test func winnerDisplacedDuringAnotherRecoveryGetsItsOwnAttempt() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf"), c = try f.stub("C.ttf")
        let links = [a, b].map { f.root.appendingPathComponent($0.lastPathComponent) }
        for (link, file) in zip(links, [a, b]) {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        }
        f.registry.files = links.map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        for (index, link) in links.enumerated() {
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: c)
            if index == 0 {
                await f.engine.blockScan(1)
                try await eventually { await f.engine.calls.last == [a.path] }
            }
        }
        await f.engine.release()
        let result = try await pending.value
        #expect(Set(result.faces.map(\.path)) == [a.path, b.path, c.path])
        #expect(result.issues.isEmpty && result.isComplete)
        #expect(try Set(f.entries().keys) == [a.path, b.path, c.path])
        #expect(await f.engine.calls.dropFirst() == [[a.path], [b.path]])
    }

    @Test func newlyPresentRegistrySurvivorReportsTheCurrentReadError() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.root.appendingPathComponent("B.ttf")
        f.registry.files = [.init(path: b.path, postscriptNames: [])]
        let store = await f.store()
        let first = try await store.refresh(.full)
        #expect(first.issues == [FontDiscovery.discoveryFailure(b.path, status: -1, errno: ENOENT)])
        try FileManager.default.moveItem(at: a, to: b)
        #expect(chmod(b.path, 0) == 0); defer { chmod(b.path, 0o600) }
        let current = await store.noteRemoved(a)
        #expect(current.issues == [FontDiscovery.discoveryFailure(b.path, status: -1, errno: EACCES)])
        #expect(current.counts.unreadableFiles == 1)
    }

    @Test func cancellationRetainsAlreadyRecoveredSurvivors() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let store = await f.store()
        _ = try await store.refresh(.full)
        await f.engine.resetCalls()
        try Data([0, 1, 0, 0, 7]).write(to: a, options: .atomic)
        let links = [a, b].map { f.root.appendingPathComponent($0.lastPathComponent) }
        for (link, file) in zip(links, [a, b]) {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        }
        f.registry.files = links.map { .init(path: $0.path, postscriptNames: []) }
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        for link in links { try FileManager.default.removeItem(at: link) }
        await f.engine.blockScan(2)
        try await eventually { await f.engine.calls.last == [b.path] }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(await store.retainedPaths == [a.path, b.path])
        let current = await store.currentSnapshot()
        #expect(current.counts.files == 2 && current.counts.duplicateFaces == 0)
        #expect(current.faces.first { $0.path == a.path }?.size == 5)
        // A's previous inode has been replaced. Cancellation preserves B's
        // earlier valid entry even though its recovery did not finish.
        let entries = try f.entries()
        #expect(Set(entries.keys) == [a.path, b.path])
        #expect((entries[a.path] as? [String: Any])?["size"] as? Int == 5)
    }

    @Test func divergedWalkedSpellingIsReportedUntilInstalled() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        let store = await f.store()
        _ = try await store.refresh(.full)
        try Data([0, 1, 0, 0, 2]).write(to: b, options: .atomic)
        try FileManager.default.removeItem(at: a)
        let removed = await store.noteRemoved(a)
        #expect(removed.counts.unreadableFiles == 1 && removed.faces.isEmpty)
        let recovered = try await store.noteInstalled(b)
        #expect(recovered.counts.unreadableFiles == 0 && recovered.faces.map(\.path) == [b.path])
    }

    @Test func removingOneNormalizationSpellingDoesNotRetireADistinctHardLink() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("Café.ttf")
        let original = file.standardized.path(percentEncoded: false)
        let other =
            original.utf8.elementsEqual(original.precomposedStringWithCanonicalMapping.utf8)
            ? original.decomposedStringWithCanonicalMapping : original.precomposedStringWithCanonicalMapping
        f.registry.files = [original, other].map { .init(path: $0, postscriptNames: []) }
        let store = await f.store()
        await store.setStatPath { path in
            FolderWalker.defaultStat(path.utf8.elementsEqual(other.utf8) ? original : path)
        }
        _ = try await store.refresh(.full)
        try FileManager.default.removeItem(at: file)
        let removed = await store.noteRemoved(file)
        guard case .unreadable(let path, "not_found", _) = removed.issues.first else {
            Issue.record("Expected the other spelling's failure")
            return
        }
        #expect(path.utf8.elementsEqual(other.utf8) && removed.counts.unreadableFiles == 1)
    }

    @Test func removingExactCollisionDoesNotRetainItsDiagnostic() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("Café.ttf"), b = try f.stub("B.ttf", in: f.root)
        let other =
            a.path.utf8.elementsEqual(a.path.precomposedStringWithCanonicalMapping.utf8)
            ? a.path.decomposedStringWithCanonicalMapping : a.path.precomposedStringWithCanonicalMapping
        f.registry.files = [a.path, other].map { .init(path: $0, postscriptNames: []) }
        let store = await f.store()
        await store.setStatPath { path in
            if path.utf8.elementsEqual(other.utf8) { return FolderWalker.defaultStat(b.path) }
            return FolderWalker.defaultStat(path)
        }
        #expect(try await store.refresh(.full).counts.unreadableFiles == 1)
        try FileManager.default.removeItem(at: b)
        let url = try #require(URL(string: "file://" + other))
        #expect(url.standardized.path(percentEncoded: false).utf8.elementsEqual(other.utf8))
        let removed = await store.noteRemoved(url)
        #expect(removed.issues.isEmpty)
        #expect(removed.faces.map(\.path) == [a.path])
    }

    @Test func vanishedInstallationAliasDoesNotDisplaceTheOriginal() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        let store = await f.store()
        _ = try await store.refresh(.full)
        await f.engine.blockNextScan()
        let pending = Task { try await store.noteInstalled(b) }
        try await eventually { await f.engine.calls.last == [b.path] }
        try FileManager.default.removeItem(at: b)
        await f.engine.release()
        let result = try await pending.value
        #expect(result.faces.map(\.path) == [a.path])
        #expect(result.counts.unreadableFiles == 1)
        #expect(try Set(f.entries().keys) == [a.path])
    }

    @Test(arguments: [false, true])
    func failedSurvivorScanNeverCommitsTheInvalidatedWinner(cancel: Bool) async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), other = try f.stub("Other.ttf")
        let link = f.root.appendingPathComponent("Link.ttf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        f.registry.files = [.init(path: link.path, postscriptNames: [])]
        let store = await f.store()
        let cacheFile = f.cache.appendingPathComponent("catalog-v1.json")
        if !cancel { _ = try await store.refresh(.full) }
        let original = try? Data(contentsOf: cacheFile)
        await f.engine.resetCalls()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try FileManager.default.removeItem(at: link)
        // Moving the barrier releases the discovery batch and holds the recovery scan.
        await f.engine.blockScan(1)
        try await eventually { await f.engine.calls.last == [a.path] }
        if cancel {
            await store.cancelRefresh()
            await #expect(throws: CancellationError.self) { try await pending.value }
            #expect(await store.retainedPaths == [other.path])
            #expect(try Set(f.entries().keys) == [other.path])
        } else {
            await f.engine.setThrowAtStart(EngineError.launchFailed("unavailable"))
            await f.engine.release()
            await #expect(throws: CatalogError.self) { try await pending.value }
            #expect(await store.retainedPaths == [link.path, other.path])
            #expect(try Data(contentsOf: cacheFile) == original)
        }
    }

    @Test func divergentNonwinningRegistrationIsReportedUntilScanned() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.root.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        f.registry.files = [a, b].map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try Data([0, 1, 0, 0, 8]).write(to: b, options: .atomic)
        await f.engine.release()
        let snapshot = try await pending.value
        #expect(snapshot.counts.unreadableFiles == 1 && snapshot.counts.files == 1)
        let recovered = try await store.noteInstalled(b)
        #expect(recovered.counts.unreadableFiles == 0 && recovered.counts.files == 2)
    }

    @Test func rewrittenUnsupportedSurvivorIsSkippedAndNeverCached() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf")
        _ = try f.stub("Other.ttf")
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try Data("unsupported data".utf8).write(to: a)
        await f.engine.release()
        let result = try await pending.value
        #expect(result.counts.unreadableFiles == 0 && result.counts.skippedFiles == 1)
        #expect(result.issues.contains(.skipped(path: a.path, reason: .unsupportedFormat)))
        #expect(try f.entries()[a.path] == nil)
        #expect(await f.engine.calls.count == 1)
    }

    @Test func explicitRemovalRetiresNonwinningSpelling() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        let store = await f.store()
        _ = try await store.refresh(.full)
        for path in [b, a] {
            try FileManager.default.removeItem(at: path)
            let result = await store.noteRemoved(path)
            #expect(result.counts.unreadableFiles == 0)
        }
    }

    @Test func scanRetargetingWinningRegistryAliasRebindsSurvivingFile() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let link = f.root.appendingPathComponent("Link.ttf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        f.registry.files = [.init(path: link.path, postscriptNames: [])]
        let store = await f.store()
        await f.engine.blockNextScan()
        let pending = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: b)
        await f.engine.release()
        let snapshot = try await pending.value
        #expect(Set(snapshot.faces.map(\.path)) == [a.path, b.path])
        #expect(snapshot.counts.unreadableFiles == 0)
        #expect(await f.engine.calls.last == [a.path])
        #expect(try Set(f.entries().keys) == [a.path, b.path])
    }

    @Test func installedTargetDisappearsDuringSurvivorScan() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        let store = await f.store()
        _ = try await store.refresh(.full)
        try Data([0, 1, 0, 0, 3]).write(to: a, options: .atomic)
        await f.engine.resetCalls()
        await f.engine.blockScan(1)
        let pending = Task { try await store.noteInstalled(a) }
        try await eventually { await f.engine.calls == [[a.path], [b.path]] }
        try FileManager.default.removeItem(at: a)
        await f.engine.release()
        let snapshot = try await pending.value
        #expect(snapshot.faces.map(\.path) == [b.path])
        #expect(snapshot.counts.unreadableFiles == 1)
        #expect(await f.engine.calls == [[a.path], [b.path]])
        #expect(try Set(f.entries().keys) == [b.path])
        #expect(await store.noteRemoved(a).counts.unreadableFiles == 0)
    }

    @Test func failedProbeOfSurvivingWalkedLinkIsReportedOnce() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = f.fonts.appendingPathComponent("B.ttf")
        try FileManager.default.linkItem(at: a, to: b)
        let store = await f.store()
        _ = try await store.refresh(.full)
        try FileManager.default.removeItem(at: a)
        await store.setStatPath { path in
            path == b.path ? .failed(status: -1, errno: EACCES) : FolderWalker.defaultStat(path)
        }
        let snapshot = await store.noteRemoved(a)
        #expect(snapshot.faces.isEmpty && snapshot.counts.unreadableFiles == 1)
        #expect(snapshot.issues.contains(FontDiscovery.discoveryFailure(b.path, status: -1, errno: EACCES)))
        await store.setStatPath(FolderWalker.defaultStat)
        #expect(try await store.noteInstalled(b).counts.unreadableFiles == 0)
    }

    @Test func cancellationDiscardsErrorsOfDisplacedWinner() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf")
        let link = f.root.appendingPathComponent("Link.ttf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        f.registry.files = [.init(path: link.path, postscriptNames: [])]
        await f.engine.setFailures([link.path])
        var config = f.configuration
        config.maxConcurrentScans = 1; config.batchMaxFiles = 1
        let store = await f.store(config: config)
        #expect(try await store.refresh(.full).counts.unreadableFiles == 1)
        try FileManager.default.removeItem(at: link)
        _ = try f.stub("B.ttf")
        await f.engine.resetCalls()
        await f.engine.blockScan(1)
        let refresh = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 2 }
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await refresh.value }
        let partial = await store.currentSnapshot()
        #expect(partial.faces.map(\.path) == [a.path])
        #expect(partial.counts.unreadableFiles == 1)
        #expect(await store.retainedPaths == [a.path])
    }

    @Test func cacheHitInstallSharesProbesForUnrelatedRegistryPaths() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        f.registry.files = [a, b].map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        _ = try await store.refresh(.full)
        let counter = StoreStatCounter()
        await store.setStatPath { counter.stat($0) }
        _ = try await store.noteInstalled(a)
        #expect(counter.count(for: b.path) == 1)
    }

    @Test func mergedGroupsKeepRegistryOrderAheadOfWalkedLinks() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf"), c = f.fonts.appendingPathComponent("C.ttf")
        try FileManager.default.linkItem(at: a, to: c)
        f.registry.files = [a, b].map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        _ = try await store.refresh(.full)
        try FileManager.default.removeItem(at: b)
        try FileManager.default.linkItem(at: c, to: b)
        _ = try await store.noteInstalled(a)
        try FileManager.default.removeItem(at: a)
        let result = await store.noteRemoved(a)
        #expect(result.faces.map(\.path) == [b.path])
    }

    @Test func normalizationDistinctRegistryAndScanErrorsAreBothReported() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("Café.ttf")
        let other =
            file.path.utf8.elementsEqual(file.path.precomposedStringWithCanonicalMapping.utf8)
            ? file.path.decomposedStringWithCanonicalMapping : file.path.precomposedStringWithCanonicalMapping
        f.registry.files = [.init(path: other, postscriptNames: [])]
        let store = await f.store()
        await store.setStatPath { path in
            if path.utf8.elementsEqual(other.utf8) { return .failed(status: -1, errno: ENOENT) }
            return FolderWalker.defaultStat(path)
        }
        await f.engine.setFailures([file.path])
        let result = try await store.refresh(.full)
        #expect(result.counts.unreadableFiles == 2)
        try FileManager.default.removeItem(at: file)
        let removed = await store.noteRemoved(file)
        #expect(removed.issues == [FontDiscovery.discoveryFailure(other, status: -1, errno: ENOENT)])
    }

    @Test func registeredSurvivorsPrecedeLexicographicallyEarlierWalkedFiles() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("A.ttf")
        let first = f.root.appendingPathComponent("First.ttc")
        let other = f.root.appendingPathComponent("Z.ttc")
        try FileManager.default.linkItem(at: file, to: first)
        try FileManager.default.linkItem(at: file, to: other)
        f.registry.files = [first, other].map { .init(path: $0.path, postscriptNames: []) }
        let store = await f.store()
        _ = try await store.refresh(.full)
        try FileManager.default.removeItem(at: first)
        let result = await store.noteRemoved(first)
        #expect(result.faces.map(\.path) == [other.path])
        #expect(result.counts.files == 1)
    }

    @Test func installingThroughRegisteredSymlinkPreservesPostScriptNames() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("A.ttf")
        let alias = f.root.appendingPathComponent("A.ttf")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        f.registry.files = [.init(path: alias.path, postscriptNames: ["Stub-A"])]
        f.registry.faces = [.init(postscriptName: "Stub-A", path: nil, priority: 1, enabled: false)]
        let store = await f.store()
        #expect(try await store.refresh(.incremental).counts.disabledFaces == 0)
        try Data([0, 1, 0, 0, 2]).write(to: file, options: .atomic)
        let installed = try await store.noteInstalled(file)
        #expect(installed.faces.map(\.path) == [file.path])
        #expect(installed.counts.disabledFaces == 0)
    }

    @Test func installRevalidatesAliasThatPreviouslyNamedAnUnrelatedFile() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let alias = f.root.appendingPathComponent("Alias.ttf")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: a)
        f.registry.files = [a, b].map { .init(path: $0.path, postscriptNames: []) }
        f.registry.faces = [.init(postscriptName: "Stub-B", path: alias.path, priority: 100, enabled: false)]
        let store = await f.store()
        #expect(try await store.refresh(.incremental).counts.disabledFaces == 0)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: b)
        let installed = try await store.noteInstalled(b)
        #expect(installed.counts.disabledFaces == 1 && installed.counts.files == 2)
        let face = try #require(installed.face(postscriptName: "Stub-B"))
        #expect(installed.annotations[face.key]?.disabledInFontBook == true)
    }

    @Test func registryPathLostDuringScanIsReportedOnceAndClearedOnReturn() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("A.ttf")
        let alias = f.root.appendingPathComponent("Alias.ttf")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        f.registry.files = [.init(path: file.path, postscriptNames: ["Stub-A"])]
        f.registry.faces = Array(
            repeating: .init(postscriptName: "Stub-A", path: alias.path, priority: 100, enabled: false), count: 2)
        let store = await f.store()
        await f.engine.blockNextScan()
        let rescan = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try FileManager.default.removeItem(at: alias)
        await f.engine.release()
        let refreshed = try await rescan.value
        #expect(refreshed.counts.unreadableFiles == 1)
        #expect(refreshed.issues.contains(.unreadable(path: alias.path, code: "not_found", message: "File not found.")))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        let restored = try await store.noteInstalled(file)
        #expect(restored.counts.unreadableFiles == 0 && restored.counts.disabledFaces == 1)
    }

    @Test func successfulRescanRevalidatesRetargetedRegistryAlias() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let alias = f.root.appendingPathComponent("Alias.ttf")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: a)
        f.registry.files = [a, b].map { .init(path: $0.path, postscriptNames: []) }
        f.registry.faces = [.init(postscriptName: "Stub-B", path: alias.path, priority: 100, enabled: false)]
        let store = await f.store()
        await f.engine.blockNextScan()
        let rescan = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: b)
        await f.engine.release()
        let refreshed = try await rescan.value
        #expect(refreshed.isComplete && refreshed.counts.disabledFaces == 1)
        let face = try #require(refreshed.face(postscriptName: "Stub-B"))
        #expect(refreshed.annotations[face.key]?.disabledInFontBook == true)
    }

    @Test func replacementAndCancelledRescanRevalidateRegistryAlias() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let file = try f.stub("A.ttf")
        let alias = f.root.appendingPathComponent("Alias.ttf")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        f.registry.files = [.init(path: file.path, postscriptNames: ["Stub-A"])]
        f.registry.faces = [.init(postscriptName: "Stub-A", path: alias.path, priority: 100, enabled: false)]
        let store = await f.store()
        #expect(try await store.refresh(.incremental).counts.disabledFaces == 1)
        try FileManager.default.moveItem(at: file, to: f.root.appendingPathComponent("first.ttf"))
        _ = try f.stub("A.ttf", bytes: Data([0, 1, 0, 0, 1, 2]))
        #expect(try await store.noteInstalled(file).counts.disabledFaces == 1)
        await f.engine.resetCalls()
        await f.engine.blockNextScan()
        let rescan = Task { try await store.refresh(.full) }
        try await eventually { await f.engine.calls.count == 1 }
        try FileManager.default.moveItem(at: file, to: f.root.appendingPathComponent("second.ttf"))
        _ = try f.stub("A.ttf")
        await store.cancelRefresh()
        await #expect(throws: CancellationError.self) { try await rescan.value }
        let retained = await store.currentSnapshot()
        #expect(retained.faces.count == 1 && retained.counts.disabledFaces == 0)
        #expect(retained.counts.disabledUnlocated == 1)
    }
    @Test func cachedRegistryIdentitiesAvoidFallbackStatsAcrossOperations() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        let a = try f.stub("A.ttf"), b = try f.stub("B.ttf")
        let missingPath = f.root.appendingPathComponent("missing.ttf").path
        f.registry.files = [
            .init(path: a.path, postscriptNames: ["Stub-A"]),
            .init(path: b.path, postscriptNames: ["Stub-B"]),
        ]
        f.registry.faces = [
            .init(postscriptName: "Stub-A", path: a.path, priority: 100, enabled: true),
            .init(postscriptName: "Stub-B", path: b.path, priority: 100, enabled: false),
            .init(postscriptName: "Missing", path: missingPath, priority: 100, enabled: false),
        ]
        let fallbackCounter = StoreFallbackCounter()
        let store = await f.store()
        await store.setFallbackResolveIdentity { path in fallbackCounter.resolve(path) }
        let snapshot = try await store.refresh(.incremental)
        #expect(snapshot.faces.count == 2)
        #expect(snapshot.counts.disabledFaces == 1)
        #expect(fallbackCounter.total == 0)

        let c = try f.stub("C.ttf")
        _ = try await store.noteInstalled(c)
        _ = await store.noteRemoved(c)
        #expect(fallbackCounter.total == 0)
    }
    @Test func benchmarkWarmIncrementalAndSystemChangeRefreshes() async throws {
        let f = try CatalogFixture(); defer { f.cleanup() }
        var files: [URL] = []
        for i in 0..<120 { files.append(try f.stub(String(format: "%03d.ttf", i))) }
        f.registry.files = files.map {
            .init(path: $0.path, postscriptNames: ["Stub-\($0.deletingPathExtension().lastPathComponent)"])
        }
        f.registry.faces = files.map {
            .init(
                postscriptName: "Stub-\($0.deletingPathExtension().lastPathComponent)", path: $0.path, priority: 100,
                enabled: true)
        }
        var config = f.configuration
        config.changeDebounce = .milliseconds(40)
        let center = NotificationCenter()
        let name = Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String)
        let store = CatalogStore(
            engine: f.engine, registry: f.registry, configuration: config, notificationCenters: [center])
        await store.setExtraFolders([f.fonts])
        _ = try await store.refresh(.incremental)

        let statCounter = StoreStatCounter()
        let fallbackCounter = StoreFallbackCounter()
        await store.setStatPath { statCounter.stat($0) }
        await store.setFallbackResolveIdentity { fallbackCounter.resolve($0) }
        f.registry.resetCalls()

        let warmStart = ContinuousClock.now
        let warm = try await store.refresh(.incremental)
        let warmElapsed = warmStart.duration(to: .now)
        #expect(warm.faces.count == 120)
        #expect(f.registry.calls == ["files", "faces", "menu"])
        #expect(fallbackCounter.total == 0)
        // One notification baseline and one post-walk validation before deduplication.
        for file in files { #expect(statCounter.count(for: file.path) == 2) }

        statCounter.reset()
        f.registry.resetCalls()
        let added = try f.stub("added.ttf")
        f.registry.files.append(.init(path: added.path, postscriptNames: ["Stub-added"]))
        f.registry.faces.append(.init(postscriptName: "Stub-added", path: added.path, priority: 100, enabled: true))
        await store.startObservingSystemChanges()
        let changeStart = ContinuousClock.now
        center.post(name: name, object: nil)
        try await eventually(timeout: .seconds(2)) {
            let snapshot = await store.currentSnapshot()
            return snapshot.isComplete && snapshot.faces.count == 121
        }
        let changeElapsed = changeStart.duration(to: .now)
        await store.stopObservingSystemChanges()

        print(
            "Catalog benchmark (120 faces): warm=\(warmElapsed), systemChange=\(changeElapsed), "
                + "registryCalls=\(f.registry.calls.count), builderFallbackStats=\(fallbackCounter.total)"
        )
        #expect(f.registry.calls == ["files", "faces", "menu"])
        #expect(fallbackCounter.total == 0)
        // The helper suspended. All registry paths get one additional reconciliation.
        for file in files + [added] { #expect(statCounter.count(for: file.path) == 3) }
    }
}

private final class StoreStatCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func stat(_ path: String) -> PathStatResult {
        lock.withLock { counts[path, default: 0] += 1 }
        return FolderWalker.defaultStat(path)
    }
    func count(for path: String) -> Int { lock.withLock { counts[path] ?? 0 } }
    func reset() { lock.withLock { counts = [:] } }
}

private final class StoreFallbackCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var total: Int { lock.withLock { calls } }
    func resolve(_ path: String) -> DiscoveredFileStamp.Identity? {
        lock.withLock { calls += 1 }
        return DiscoveredFileStamp(path)?.identity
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
