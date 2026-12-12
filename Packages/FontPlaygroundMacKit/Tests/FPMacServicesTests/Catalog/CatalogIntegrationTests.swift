import CoreText
import Darwin
import FPCore
import FPEngineClient
import Foundation
import Testing

@testable import FPMacServices

actor CountingCatalogEngine: EngineRunning {
    let base: any EngineRunning
    private(set) var scanCalls = 0
    init(_ base: any EngineRunning) { self.base = base }
    func hello() async throws -> EngineHello { try await base.hello() }
    private func count() { scanCalls += 1 }
    nonisolated func startHello() -> EngineOperation<EngineHello> { base.startHello() }
    nonisolated func startScan(files: [String], maxWorkers: Int?) -> EngineOperation<ScanEvent> {
        let operation = base.startScan(files: files, maxWorkers: maxWorkers)
        let stream = AsyncThrowingStream<ScanEvent, any Error> { continuation in
            let task = Task {
                await self.count()
                do {
                    try await operation.consume { continuation.yield($0) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return EngineOperation(events: stream, cancelAndWait: operation.cancelAndWait)
    }
    nonisolated func startForge(_ request: ForgeRequest) -> EngineOperation<ForgeEvent> {
        base.startForge(request)
    }
    nonisolated func scan(files: [String]) -> AsyncThrowingStream<ScanEvent, any Error> {
        scan(files: files, maxWorkers: nil)
    }
    nonisolated func scan(files: [String], maxWorkers: Int?) -> AsyncThrowingStream<ScanEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.count()
                do {
                    for try await event in base.scan(files: files, maxWorkers: maxWorkers) { continuation.yield(event) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    nonisolated func forge(_ request: ForgeRequest) -> AsyncThrowingStream<ForgeEvent, any Error> {
        base.forge(request)
    }
}
enum CatalogProcessMetrics {
    static func children() -> Set<pid_t> {
        var pids = [pid_t](repeating: 0, count: 4096)
        let bytes = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard bytes > 0 else { return [] }
        return Set(pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).filter { $0 > 0 })
    }
    static func footprint() throws -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        #expect(result == KERN_SUCCESS)
        return info.phys_footprint
    }
}
actor CatalogChildMonitor {
    private(set) var seen: Set<pid_t> = []
    func sample() { seen.formUnion(CatalogProcessMetrics.children()) }
    func exited(excluding before: Set<pid_t>) -> Bool {
        seen.subtracting(before).allSatisfy { kill($0, 0) == -1 && errno == ESRCH }
    }
}
extension InstallationIntegration {
    struct CatalogIntegrationTests {
        @Test(.enabled(if: TestEnv.enginePython != nil)) func realHelperScansFixturesAndLeavesNoChildren() async throws
        {
            let f = try CatalogFixture(); defer { f.cleanup() }
            let tag = TestEnv.tag()
            let specs: [FontSpec] = [
                .init(file: "Static.ttf", family: "Catalog Static \(tag)", postscriptName: "CatStatic-\(tag)"),
                .init(
                    file: "Collection.ttc", family: "Catalog TTC \(tag)",
                    faces: [
                        .init(file: "", family: "Catalog TTC One \(tag)", postscriptName: "CatTTC1-\(tag)"),
                        .init(file: "", family: "Catalog TTC Two \(tag)", postscriptName: "CatTTC2-\(tag)"),
                    ]),
                .init(
                    file: "Variable.ttf", family: "Catalog Variable \(tag)", postscriptName: "CatVariable-\(tag)",
                    axes: [.init(tag: "wght", min: 100, default: 400, max: 900)]),
                .init(file: "NoOS2.ttf", family: "Catalog NoOS2 \(tag)", postscriptName: "CatNoOS2-\(tag)", os2: false),
                .init(
                    file: "Forged.ttf", family: "Catalog Forged \(tag)", postscriptName: "CatForged-\(tag)",
                    notice: MacServicesConstants.forgedNotice),
                .init(
                    file: "Localized.ttf", family: "Catalog Local \(tag)", postscriptName: "CatLocal-\(tag)",
                    localizedFamily: ["0411": "カタログ \(tag)"]),
            ]
            _ = try FixtureFonts.build(specs, in: f.fonts)
            let engine = try realCatalogEngine(temporary: f.root.appendingPathComponent("helper"))
            let store = CatalogStore(engine: engine, registry: f.registry, configuration: f.configuration)
            await store.setExtraFolders([f.fonts])
            let before = CatalogProcessMetrics.children(), monitor = CatalogChildMonitor()
            let poll = Task {
                while !Task.isCancelled { await monitor.sample(); try? await Task.sleep(for: .milliseconds(10)) }
            }
            defer { poll.cancel() }
            let snapshot = try await store.refresh(.incremental); await monitor.sample(); poll.cancel()
            #expect(snapshot.counts.files == 6); #expect(snapshot.faces.count == 7);
            #expect(snapshot.counts.unreadableFiles == 0)
            #expect(
                Set(snapshot.faces.compactMap(\.postscriptName))
                    == Set(
                        ["CatStatic", "CatTTC1", "CatTTC2", "CatVariable", "CatNoOS2", "CatForged", "CatLocal"].map {
                            $0 + "-" + tag
                        }))
            #expect(snapshot.face(postscriptName: "CatForged-" + tag)?.isForged == true)
            #expect(snapshot.face(postscriptName: "CatVariable-" + tag)?.isVariable == true)
            #expect(snapshot.face(postscriptName: "CatLocal-" + tag)?.localNames.contains("カタログ " + tag) == true)
            try await eventually(timeout: .seconds(3)) { await monitor.exited(excluding: before) }
        }
    }
    struct CatalogRealFontsTests {
        @Test(.enabled(if: TestEnv.appleFonts && TestEnv.enginePython != nil)) func coldWarmBudgetsAndContent()
            async throws
        {
            let f = try CatalogFixture(); defer { f.cleanup() }
            var configuration = CatalogConfiguration.standard(); configuration.cacheDirectory = f.cache
            let registry = CoreTextFontRegistry(),
                engine = CountingCatalogEngine(
                    try realCatalogEngine(temporary: f.root.appendingPathComponent("helper")))
            let store = CatalogStore(engine: engine, registry: registry, configuration: configuration)
            let beforeChildren = CatalogProcessMetrics.children(), memoryBefore = try CatalogProcessMetrics.footprint(),
                monitor = CatalogChildMonitor()
            let poll = Task {
                while !Task.isCancelled { await monitor.sample(); try? await Task.sleep(for: .milliseconds(10)) }
            }
            defer { poll.cancel() }
            let start = ContinuousClock.now, snapshot = try await store.refresh(.incremental),
                cold = start.duration(to: .now)
            let memoryAfter = try CatalogProcessMetrics.footprint(); await monitor.sample(); poll.cancel()
            try await eventually(timeout: .seconds(3)) { await monitor.exited(excluding: beforeChildren) }
            #expect(cold <= .seconds(15)); #expect(memoryAfter <= memoryBefore + 200 * 1024 * 1024)
            let warmEngine = CountingCatalogEngine(
                try realCatalogEngine(temporary: f.root.appendingPathComponent("helper-warm")))
            let warmStore = CatalogStore(engine: warmEngine, registry: registry, configuration: configuration)
            let warmStart = ContinuousClock.now, warmSnapshot = try await warmStore.refresh(.incremental),
                warm = warmStart.duration(to: .now)
            print(
                "WP-401 catalog: files=\(snapshot.counts.files), faces=\(snapshot.faces.count), cold=\(cold), warm=\(warm), footprintDelta=\(Int64(memoryAfter) - Int64(memoryBefore)), warmScans=\(await warmEngine.scanCalls)"
            )
            #expect(warm <= .seconds(1.5)); #expect(await warmEngine.scanCalls == 0)
            #expect(warmSnapshot.faces == snapshot.faces)
            #expect(CatalogReport.check(snapshot, menuVisible: registry.menuVisiblePostScriptNames()).isEmpty)
            if FileManager.default.fileExists(atPath: "/System/Library/Fonts/Times.ttc") {
                let times = try #require(snapshot.face(postscriptName: "Times-Roman"))
                #expect(snapshot.annotations[times.key]?.hiddenFromMenus == true)
            }
        }
        @Test(.enabled(if: TestEnv.appleFonts)) func coreTextRefreshRunsSingleEnumerationAndStatPass() async throws {
            let f = try CatalogFixture(); defer { f.cleanup() }
            var configuration = f.configuration
            configuration.standardFolders = [URL(fileURLWithPath: "/System/Library/Fonts")]
            configuration.changeDebounce = .milliseconds(50)
            let registryCounter = CoreTextBenchmarkCounter()
            let family = "FPBench" + TestEnv.tag()
            let fixtureName = family + ".ttf"
            var hooks = registryCounter.hooks
            hooks.includePath = { path in
                path.hasPrefix("/System/Library/Fonts/")
                    || (path.hasSuffix("/" + fixtureName)
                        && DiscoveredFileStamp.inside(URL(fileURLWithPath: path), folder: f.fonts))
            }
            let registry = CoreTextFontRegistry(hooks: hooks)
            let center = NotificationCenter()
            let name = Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String)
            let store = CatalogStore(
                engine: f.engine, registry: registry, configuration: configuration, notificationCenters: [center])
            _ = try await store.refresh(.incremental)

            registryCounter.reset()
            let fallbackCounter = CoreTextFallbackCounter()
            await store.setFallbackResolveIdentity { fallbackCounter.resolve($0) }
            let warmStart = ContinuousClock.now
            let warmSnapshot = try await store.refresh(.incremental)
            let warmElapsed = warmStart.duration(to: .now)
            #expect(!warmSnapshot.faces.isEmpty)
            #expect(registryCounter.availableFontURLs == 1)
            #expect(registryCounter.availableCollections == [true])
            #expect(registryCounter.availablePostScriptNames == 1)
            #expect(fallbackCounter.total == 0)

            let extraURL = try FixtureFonts.build([.init(file: fixtureName, family: family)], in: f.fonts)[0]
            try ProcessScopeFonts.register(extraURL)
            defer { ProcessScopeFonts.unregister(extraURL) }
            registryCounter.reset()
            await store.startObservingSystemChanges()
            let changeStart = ContinuousClock.now
            center.post(name: name, object: nil)
            try await eventually(timeout: .seconds(5)) {
                let complete = await store.currentSnapshot()
                return complete.isComplete && complete.faces.contains { $0.path.hasSuffix("/" + fixtureName) }
            }
            #expect(await store.refreshCount == 3)
            let changeElapsed = changeStart.duration(to: .now)
            await store.stopObservingSystemChanges()

            print(
                "CoreText catalog benchmark (files=\(warmSnapshot.counts.files)): "
                    + "warm=\(warmElapsed), systemChange=\(changeElapsed)"
            )
            #expect(registryCounter.availableFontURLs == 1)
            #expect(registryCounter.availableCollections == [true])
            #expect(registryCounter.availablePostScriptNames == 1)
            #expect(fallbackCounter.total == 0)
        }
    }
}

private final class CoreTextBenchmarkCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _availableFontURLs = 0
    private var _availableCollections: [Bool] = []
    private var _availablePostScriptNames = 0
    var availableFontURLs: Int { lock.withLock { _availableFontURLs } }
    var availableCollections: [Bool] { lock.withLock { _availableCollections } }
    var availablePostScriptNames: Int { lock.withLock { _availablePostScriptNames } }
    func reset() {
        lock.withLock {
            _availableFontURLs = 0
            _availableCollections = []
            _availablePostScriptNames = 0
        }
    }
    var hooks: CoreTextFontRegistry.Hooks {
        CoreTextFontRegistry.Hooks(
            onCopyAvailableFontURLs: { [self] in lock.withLock { _availableFontURLs += 1 } },
            onCreateAvailableCollection: { [self] includeDisabled in
                lock.withLock { _availableCollections.append(includeDisabled) }
            },
            onCopyAvailablePostScriptNames: { [self] in lock.withLock { _availablePostScriptNames += 1 } })
    }
}

private final class CoreTextFallbackCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var total: Int { lock.withLock { calls } }
    func resolve(_ path: String) -> DiscoveredFileStamp.Identity? {
        lock.withLock { calls += 1 }
        return DiscoveredFileStamp(path)?.identity
    }
}
