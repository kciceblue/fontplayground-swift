import CoreText
import FPCore
import FPMacServices
import Foundation
import os

private struct FontCacheKey: Hashable, Sendable {
    let face: FaceKey
    let size: CGFloat
}

private struct FontLoadItem: Sendable {
    let key: FontCacheKey
    let request: FaceRenderRequest
}

private struct FontLoadOutcome: Sendable {
    let key: FontCacheKey
    let face: FaceRecord
    let result: Result<RenderedFont, any Error>
}

private actor RowFontLoader {
    private let renderer: any FontRendering

    init(renderer: any FontRendering) {
        self.renderer = renderer
    }

    func loadBatch(_ items: [FontLoadItem]) -> [FontLoadOutcome] {
        var outcomes: [FontLoadOutcome] = []
        outcomes.reserveCapacity(items.count)
        for item in items {
            if Task.isCancelled { break }
            do {
                let rendered = try renderer.font(for: item.request)
                outcomes.append(FontLoadOutcome(key: item.key, face: item.request.face, result: .success(rendered)))
            } catch {
                outcomes.append(FontLoadOutcome(key: item.key, face: item.request.face, result: .failure(error)))
            }
        }
        return outcomes
    }
}

@MainActor final class RowFontCache {
    private struct Entry {
        let font: CTFont
        var used: UInt64
    }

    private let loader: RowFontLoader
    private let capacity: Int
    private let batchSize: Int
    private var entries: [FontCacheKey: Entry] = [:]
    private var failures: Set<FontCacheKey> = []
    private var priorityPending: [(FontCacheKey, FaceRecord)] = []
    private var prefetchPending: [(FontCacheKey, FaceRecord)] = []
    private var queued: Set<FontCacheKey> = []
    private var inFlight: Set<FontCacheKey> = []
    private var tick: UInt64 = 0
    private var generation: UInt64 = 0
    private var drainTask: Task<Void, Never>?
    private let signposter = OSSignposter(subsystem: "io.github.kciceblue.fontplayground", category: "Picker")
    var onFontsReady: (Set<FaceKey>) -> Void = { _ in }

    init(renderer: any FontRendering, capacity: Int = 512, batchSize: Int = 6) {
        loader = RowFontLoader(renderer: renderer)
        self.capacity = max(1, capacity)
        self.batchSize = max(1, batchSize)
    }

    func font(for face: FaceRecord, size: CGFloat) -> CTFont? {
        let key = FontCacheKey(face: face.key, size: size)
        if var entry = entries[key] {
            tick &+= 1
            entry.used = tick
            entries[key] = entry
            return entry.font
        }
        guard !failures.contains(key) else { return nil }
        enqueue(key, face: face, preferred: true)
        scheduleDrain()
        return nil
    }

    func prefetch(_ faces: [FaceRecord], sizes: [CGFloat]) {
        for face in faces {
            for size in sizes {
                enqueue(FontCacheKey(face: face.key, size: size), face: face, preferred: false)
            }
        }
        if !priorityPending.isEmpty || !prefetchPending.isEmpty { scheduleDrain() }
    }

    func removeAll() {
        drainTask?.cancel()
        drainTask = nil
        generation &+= 1
        entries = [:]
        failures = []
        priorityPending = []
        prefetchPending = []
        queued = []
        inFlight = []
    }

    private func enqueue(_ key: FontCacheKey, face: FaceRecord, preferred: Bool) {
        guard entries[key] == nil, !failures.contains(key), !inFlight.contains(key) else { return }
        if queued.insert(key).inserted {
            if preferred {
                priorityPending.append((key, face))
            } else {
                prefetchPending.append((key, face))
            }
        } else if preferred, let index = prefetchPending.firstIndex(where: { $0.0 == key }) {
            let item = prefetchPending.remove(at: index)
            priorityPending.append(item)
        }
    }

    private func nextBatch() -> [FontLoadItem] {
        var batch: [FontLoadItem] = []
        batch.reserveCapacity(batchSize)
        while batch.count < batchSize {
            let next: (FontCacheKey, FaceRecord)
            if !priorityPending.isEmpty {
                next = priorityPending.removeFirst()
            } else if !prefetchPending.isEmpty {
                next = prefetchPending.removeFirst()
            } else {
                break
            }
            queued.remove(next.0)
            inFlight.insert(next.0)
            batch.append(FontLoadItem(key: next.0, request: .init(face: next.1, pointSize: next.0.size)))
        }
        return batch
    }

    private func store(_ font: CTFont, for key: FontCacheKey) {
        tick &+= 1
        entries[key] = Entry(font: font, used: tick)
        while entries.count > capacity, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            entries.removeValue(forKey: oldest)
        }
    }

    private func scheduleDrain() {
        guard drainTask == nil else { return }
        let loadGeneration = generation
        let loader = self.loader
        drainTask = Task(priority: .userInitiated) { [weak self] in
            while true {
                guard let self, !Task.isCancelled, self.generation == loadGeneration else { return }
                let batch = self.nextBatch()
                if batch.isEmpty {
                    self.drainTask = nil
                    return
                }
                let interval = self.signposter.beginInterval("RowFonts")
                let outcomes = await loader.loadBatch(batch)
                self.signposter.endInterval("RowFonts", interval)
                guard !Task.isCancelled, self.generation == loadGeneration else { return }
                for item in batch { self.inFlight.remove(item.key) }
                var ready: Set<FaceKey> = []
                for outcome in outcomes {
                    switch outcome.result {
                    case .success(let rendered):
                        self.store(rendered.ctFont, for: outcome.key)
                        ready.insert(outcome.key.face)
                    case .failure(let error):
                        self.failures.insert(outcome.key)
                        NSLog(
                            "Picker font unavailable at %@#%d: %@",
                            outcome.face.path, outcome.face.index, String(describing: error))
                    }
                }
                if !ready.isEmpty { self.onFontsReady(ready) }
            }
        }
    }
}
