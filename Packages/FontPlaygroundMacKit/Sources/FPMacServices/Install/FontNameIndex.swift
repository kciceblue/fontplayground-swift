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
    func entries() throws -> [FontNameEntry] {
        var retried = false
        while true {
            let snapshot = state.withLock { $0 }
            if !retried, let cached = snapshot.fingerprint, cached == source.fingerprint() {
                if state.withLock({ $0.generation == snapshot.generation }) { return snapshot.entries }
                continue
            }
            let rebuilt = source.buildSnapshot(reusing: retried ? [:] : snapshot.fileCache)
            // Retry enumeration and fingerprinting together. A stamp from an earlier attempt can
            // falsely validate a different set of registered files.
            guard rebuilt.stable, source.fingerprint() == rebuilt.fingerprint else {
                if !retried { retried = true; continue }
                throw InstallError.fileSystem(operation: "stat", message: String(cString: strerror(EAGAIN)))
            }
            let published = state.withLock { current in
                guard current.generation == snapshot.generation else { return false }
                current.generation &+= 1
                current.fingerprint = rebuilt.fingerprint
                current.entries = rebuilt.entries
                current.fileCache = rebuilt.fileCache
                return true
            }
            // An invalidation or a newer rebuild won. Also discard the stale per-file cache.
            if published { return rebuilt.entries }
        }
    }
    func invalidate() {
        state.withLock { current in
            current.generation &+= 1
            current.fingerprint = nil
        }
    }
}
