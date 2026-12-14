import CoreText
import FPCore
import FPMacServices
import Foundation
import os

@MainActor final class RowFontCache {
    // FaceKey accepts normalized aliases. A failed file lookup belongs only to the exact spelling tried.
    private struct FileFace: Hashable, Sendable {
        let key: FaceKey
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.key.index == rhs.key.index && lhs.key.path.utf8.elementsEqual(rhs.key.path.utf8)
        }
        func hash(into hasher: inout Hasher) { hasher.combine(key) }
    }
    private struct Key: Hashable, Sendable {
        let face: FileFace
        let size: CGFloat
        let fileSize: Int
        let mtime: Double
        let postscriptName: String?
        let axes: [FaceRecord.Axis]
        let isVariable: Bool

        // A throttled table can still request an old record during a rescan. Keep those loads
        // separate without hashing the entire coverage of a CJK face on every draw.
        init(face: FaceRecord, size: CGFloat) {
            self.face = FileFace(key: face.key)
            self.size = size
            fileSize = face.size
            mtime = face.mtime
            postscriptName = face.postscriptName
            axes = face.axes
            isVariable = face.isVariable
        }
    }
    static func sameRenderingIdentity(_ lhs: FaceRecord, _ rhs: FaceRecord) -> Bool {
        Key(face: lhs, size: 1) == Key(face: rhs, size: 1)
    }
    private struct Entry {
        let font: RenderedFont
        let generation: UInt64

        func usable(in session: UInt64) -> Bool { generation == session || !font.hasFileStamp }
    }
    private struct Request: Sendable {
        let key: Key
        let face: FaceRecord
        var previous: RenderedFont?
        var previewText: String?
    }
    private enum LoadOutcome: Sendable {
        case loaded(Key, RenderedFont)
        case failed(Key, FaceRecord, String)
    }

    private let renderer: any FontRendering
    private let canLoad: () -> Bool
    private let maxConcurrentLoads: Int
    private let maxPending: Int
    private let entries: LRUCache<Key, Entry>
    private var failures: Set<Key> = []
    private var visiblePending: [Request] = []
    private var marginPending: [Request] = []
    private var queued: Set<Key> = []
    private var inFlight: Set<Key> = []
    private var preview: (sample: String, sampleSize: CGFloat, familySize: CGFloat)?
    private var startScheduled = false
    private var workerTasks: [UUID: Task<Void, Never>] = [:]
    private var generation: UInt64 = 0
    private var readyFaces: Set<FaceKey> = []
    private var notifyTask: Task<Void, Never>?
    private nonisolated static let signposter = OSSignposter(
        subsystem: "io.github.kciceblue.fontplayground", category: "Picker")
    var onFailedFace: (FaceRecord) -> Void = { _ in }
    var onFailuresCleared: () -> Void = {}
    var onInvalidated: () -> Void = {}
    var onFontsReady: (Set<FaceKey>) -> Void = { _ in }
    var pendingCount: Int { visiblePending.count + marginPending.count }
    var cachedCount: Int { entries.count }
    var isIdle: Bool { workerTasks.isEmpty && queued.isEmpty }

    init(
        renderer: any FontRendering, capacity: Int = 512, maxConcurrentLoads: Int = 4, maxPending: Int = 128,
        canLoad: @escaping () -> Bool = { true }
    ) {
        self.renderer = renderer
        self.canLoad = canLoad
        entries = LRUCache(capacity: max(1, capacity))
        self.maxConcurrentLoads = max(1, maxConcurrentLoads)
        self.maxPending = max(1, maxPending)
    }

    func isCached(_ face: FaceRecord, size: CGFloat) -> Bool {
        isReady(Key(face: face, size: size))
    }

    private func isReady(_ key: Key) -> Bool {
        entries.peek(key)?.usable(in: generation) == true
    }

    func font(for face: FaceRecord, size: CGFloat) -> CTFont? {
        let key = Key(face: face, size: size)
        if let entry = entries.value(for: key), entry.usable(in: generation) { return entry.font.ctFont }
        // Outgoing cells can still draw while the sidebar animates closed.
        guard canLoad(), !failures.contains(key) else { return nil }
        enqueueVisible(Request(key: key, face: face))
        scheduleWorkers()
        return nil
    }

    func clearViewport() {
        preview = nil
        visiblePending.removeAll(keepingCapacity: true)
        marginPending.removeAll(keepingCapacity: true)
        queued.removeAll(keepingCapacity: true)
    }

    func updateViewport(
        visible: [FaceRecord], margin: [FaceRecord], sizes: [CGFloat],
        preview: (sample: String, sampleSize: CGFloat, familySize: CGFloat)? = nil
    ) {
        clearViewport()
        guard canLoad() else { return }
        self.preview = preview
        for size in sizes {
            for face in visible {
                let key = Key(face: face, size: size)
                guard !isReady(key), !failures.contains(key), !inFlight.contains(key) else { continue }
                if queued.insert(key).inserted {
                    visiblePending.append(Request(key: key, face: face))
                }
            }
        }
        for size in sizes {
            for face in margin {
                let key = Key(face: face, size: size)
                guard !isReady(key), !failures.contains(key), !inFlight.contains(key) else { continue }
                if queued.insert(key).inserted {
                    marginPending.append(Request(key: key, face: face))
                }
            }
        }
        trimPendingToCap()
        scheduleWorkers()
    }

    private func enqueueVisible(_ request: Request) {
        guard !isReady(request.key), !failures.contains(request.key), !inFlight.contains(request.key) else {
            return
        }
        if queued.contains(request.key) {
            if let index = marginPending.firstIndex(where: { $0.key == request.key }) {
                marginPending.remove(at: index)
                visiblePending.append(request)
            }
            return
        }
        queued.insert(request.key)
        visiblePending.append(request)
        trimPendingToCap()
    }

    private func trimPendingToCap() {
        while visiblePending.count + marginPending.count > maxPending {
            if let dropped = marginPending.popLast() {
                queued.remove(dropped.key)
            } else if let dropped = visiblePending.popLast() {
                queued.remove(dropped.key)
            } else {
                break
            }
        }
    }

    private func popNextRequest() -> Request? {
        while !visiblePending.isEmpty || !marginPending.isEmpty {
            var request = visiblePending.isEmpty ? marginPending.removeFirst() : visiblePending.removeFirst()
            queued.remove(request.key)
            guard !isReady(request.key), !failures.contains(request.key), !inFlight.contains(request.key) else {
                continue
            }
            request.previous = entries.peek(request.key)?.font
            if let preview {
                if request.key.size == preview.sampleSize { request.previewText = preview.sample }
                if request.key.size == preview.familySize { request.previewText = request.face.family }
            }
            return request
        }
        return nil
    }

    // Bounds notifications and cell draws can enqueue several overlapping viewports in one
    // turn. Let the main actor finish drawing before starting CoreText descriptor work.
    private func scheduleWorkers() {
        guard !startScheduled, !queued.isEmpty, workerTasks.count < maxConcurrentLoads else { return }
        startScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.startScheduled = false
            guard self.canLoad() else { self.clearViewport(); return }
            self.startWorkersIfNeeded()
        }
    }

    private func startWorkersIfNeeded() {
        while workerTasks.count < maxConcurrentLoads, let request = popNextRequest() {
            let workerID = UUID()
            let renderer = self.renderer
            let generation = self.generation
            inFlight.insert(request.key)
            workerTasks[workerID] = Task.detached(priority: .userInitiated) { [weak self] in
                var current: Request? = request
                while let next = current, !Task.isCancelled {
                    let outcome = Self.loadFont(next, renderer: renderer)
                    guard let self else { return }
                    current = await self.finishLoad(outcome, generation: generation, workerID: workerID)
                }
                if let self {
                    await self.workerDidExit(workerID: workerID)
                }
            }
        }
    }

    private nonisolated static func loadFont(_ request: Request, renderer: any FontRendering) -> LoadOutcome {
        let interval = signposter.beginInterval("RowFonts", id: signposter.makeSignpostID())
        defer { signposter.endInterval("RowFonts", interval) }
        do {
            // Extra folders are not watched. Check only requested rows, on the bounded worker pool.
            if let previous = request.previous, previous.isFileCurrent {
                return .loaded(request.key, previous)
            }
            let rendered = try renderer.font(for: .init(face: request.face, pointSize: request.key.size))
            // Descriptor creation alone leaves layout and glyph tables cold. Resolve the requested
            // preview on this worker before the cell's first draw. Layout objects stay on this thread.
            if let text = request.previewText, !Task.isCancelled {
                let line = CTLineCreateWithAttributedString(
                    NSAttributedString(
                        string: text,
                        attributes: [NSAttributedString.Key(kCTFontAttributeName as String): rendered.ctFont]))
                _ = CTLineGetImageBounds(line, nil)
            }
            return .loaded(request.key, rendered)
        } catch {
            return .failed(request.key, request.face, String(describing: error))
        }
    }

    private func finishLoad(_ outcome: LoadOutcome, generation: UInt64, workerID: UUID) -> Request? {
        guard generation == self.generation else {
            workerTasks.removeValue(forKey: workerID)
            return nil
        }
        switch outcome {
        case .loaded(let key, let rendered):
            inFlight.remove(key)
            entries.insert(Entry(font: rendered, generation: generation), for: key)
            readyFaces.insert(key.face.key)
            scheduleNotify()
        case .failed(let key, let face, let message):
            inFlight.remove(key)
            failures.insert(key)
            onFailedFace(face)
            NSLog("Picker font unavailable at %@#%d: %@", face.path, face.index, message)
        }
        guard !Task.isCancelled, let next = popNextRequest() else {
            workerTasks.removeValue(forKey: workerID)
            return nil
        }
        inFlight.insert(next.key)
        return next
    }

    private func workerDidExit(workerID: UUID) {
        workerTasks.removeValue(forKey: workerID)
        if !visiblePending.isEmpty || !marginPending.isEmpty {
            startWorkersIfNeeded()
        }
    }

    private func scheduleNotify() {
        guard notifyTask == nil else { return }
        notifyTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.notifyTask = nil
            let ready = self.readyFaces
            self.readyFaces = []
            if !ready.isEmpty {
                self.onFontsReady(ready)
            }
        }
    }

    func invalidateCatalog() {
        removeAll()
        refreshViewport()
    }

    /// An in-place reopen or filtered-out catalog change can leave the table cells intact.
    /// Refresh them even if validation fails and there is no new font to announce.
    private func refreshViewport() {
        let expected = generation
        Task { @MainActor [weak self] in
            guard let self, expected == self.generation else { return }
            self.onInvalidated()
        }
    }

    func removeAll() {
        resetRequests()
        entries.removeAll()
        failures = []
        onFailuresCleared()
    }

    /// Retain completed entries, but do not let a load from the old session validate the new one.
    func beginSession() {
        resetRequests()
        refreshViewport()
    }

    private func resetRequests() {
        generation &+= 1
        for task in workerTasks.values { task.cancel() }
        // Cancelled loads still occupy a worker slot until the renderer returns.
        notifyTask?.cancel()
        notifyTask = nil
        clearViewport()
        inFlight = []
        readyFaces = []
    }
}
