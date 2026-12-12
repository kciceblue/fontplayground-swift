import Foundation
import os

final class FontNameIndex: Sendable {
    private struct State: Sendable {
        var generation: UInt64 = 0
        var fingerprint: [String]?
        var entries: [FontNameEntry] = []
        var fileCache: [InstallerFileStat.Identity: SystemFontNameSource.CachedFontFile] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let source: SystemFontNameSource
    init(source: SystemFontNameSource) { self.source = source }
    func entries() -> [FontNameEntry] {
        let fingerprint = source.fingerprint()
        let snapshot = state.withLock { $0 }
        if snapshot.fingerprint == fingerprint {
            return snapshot.entries
        }
        let rebuilt = source.buildSnapshot(reusing: snapshot.fileCache)
        state.withLock { current in
            if current.generation == snapshot.generation {
                current.fingerprint = fingerprint
                current.entries = rebuilt.entries
                current.fileCache = rebuilt.fileCache
            } else {
                for (identity, cached) in rebuilt.fileCache where current.fileCache[identity] == nil {
                    current.fileCache[identity] = cached
                }
            }
        }
        return rebuilt.entries
    }
    func invalidate() {
        state.withLock { current in
            current.generation &+= 1
            current.fingerprint = nil
        }
    }
}
