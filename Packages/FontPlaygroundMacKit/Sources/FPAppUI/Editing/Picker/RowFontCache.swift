import CoreText
import FPCore
import FPMacServices
import Foundation
import os

@MainActor final class RowFontCache {
    private struct Key: Hashable, Sendable {
        let face: FaceKey
        let size: CGFloat
        let fileSize: Int
        let mtime: Double
        let postscriptName: String?
        let axes: [FaceRecord.Axis]
        let isVariable: Bool

        // A throttled table can still request an old record during a rescan. Keep those loads
        // separate without hashing the entire coverage of a CJK face on every draw.
        init(face: FaceRecord, size: CGFloat) {
            self.face = face.key
            self.size = size
            fileSize = face.size
            mtime = face.mtime
            postscriptName = face.postscriptName
            axes = face.axes
            isVariable = face.isVariable
        }
    }
    private struct Request: Sendable {
        let key: Key
        let face: FaceRecord
    }
    private struct Entry {
        let font: CTFont
        var used: UInt64
    }
    private enum LoadOutcome: Sendable {
        case loaded(Key, RenderedFont)
        case failed(Key, FaceRecord, String)
    }

    private let renderer: any FontRendering
    private let capacity: Int
    private let maxConcurrentLoads: Int
    private let maxPending: Int
    private var entries: [Key: Entry] = [:]
    private var failures: Set<Key> = []
    private var visiblePending: [Request] = []
    private var marginPending: [Request] = []
    private var queued: Set<Key> = []
    private var inFlight: Set<Key> = []
    private var workerTasks: [UUID: Task<Void, Never>] = [:]
    private var generation: UInt64 = 0
    private var tick: UInt64 = 0
    private var readyFaces: Set<FaceKey> = []
    private var notifyTask: Task<Void, Never>?
    private nonisolated static let signposter = OSSignposter(
        subsystem: "io.github.kciceblue.fontplayground", category: "Picker")
    var onFontsReady: (Set<FaceKey>) -> Void = { _ in }
    var pendingCount: Int { visiblePending.count + marginPending.count }
    var cachedCount: Int { entries.count }
    var isIdle: Bool { workerTasks.isEmpty && queued.isEmpty }

    init(
        renderer: any FontRendering, capacity: Int = 512, maxConcurrentLoads: Int = 4, maxPending: Int = 128
    ) {
        self.renderer = renderer
        self.capacity = max(1, capacity)
        self.maxConcurrentLoads = max(1, maxConcurrentLoads)
        self.maxPending = max(1, maxPending)
    }

    func font(for face: FaceRecord, size: CGFloat) -> CTFont? {
        let key = Key(face: face, size: size)
        tick &+= 1
        if var entry = entries[key] {
            entry.used = tick
            entries[key] = entry
            return entry.font
        }
        guard !failures.contains(key) else { return nil }
        enqueueVisible(Request(key: key, face: face))
        startWorkersIfNeeded()
        return nil
    }

    func updateViewport(visible: [FaceRecord], margin: [FaceRecord], sizes: [CGFloat]) {
        visiblePending.removeAll(keepingCapacity: true)
        marginPending.removeAll(keepingCapacity: true)
        queued.removeAll(keepingCapacity: true)

        for size in sizes {
            for face in visible {
                let key = Key(face: face, size: size)
                guard entries[key] == nil, !failures.contains(key), !inFlight.contains(key) else { continue }
                if queued.insert(key).inserted {
                    visiblePending.append(Request(key: key, face: face))
                }
            }
        }
        for size in sizes {
            for face in margin {
                let key = Key(face: face, size: size)
                guard entries[key] == nil, !failures.contains(key), !inFlight.contains(key) else { continue }
                if queued.insert(key).inserted {
                    marginPending.append(Request(key: key, face: face))
                }
            }
        }
        trimPendingToCap()
        startWorkersIfNeeded()
    }

    private func enqueueVisible(_ request: Request) {
        guard entries[request.key] == nil, !failures.contains(request.key), !inFlight.contains(request.key) else {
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
        while !visiblePending.isEmpty {
            let request = visiblePending.removeFirst()
            queued.remove(request.key)
            if entries[request.key] == nil, !failures.contains(request.key), !inFlight.contains(request.key) {
                return request
            }
        }
        while !marginPending.isEmpty {
            let request = marginPending.removeFirst()
            queued.remove(request.key)
            if entries[request.key] == nil, !failures.contains(request.key), !inFlight.contains(request.key) {
                return request
            }
        }
        return nil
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
        let interval = signposter.beginInterval("RowFonts")
        defer { signposter.endInterval("RowFonts", interval) }
        do {
            let rendered = try renderer.font(for: .init(face: request.face, pointSize: request.key.size))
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
            tick &+= 1
            entries[key] = Entry(font: rendered.ctFont, used: tick)
            if entries.count > capacity, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
                entries.removeValue(forKey: oldest)
            }
            readyFaces.insert(key.face)
            scheduleNotify()
        case .failed(let key, let face, let message):
            inFlight.remove(key)
            failures.insert(key)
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

    func removeAll() {
        generation &+= 1
        for task in workerTasks.values { task.cancel() }
        // Cancelled loads still occupy a worker slot until the renderer returns.
        notifyTask?.cancel()
        notifyTask = nil
        entries = [:]
        failures = []
        visiblePending = []
        marginPending = []
        queued = []
        inFlight = []
        readyFaces = []
    }
}
