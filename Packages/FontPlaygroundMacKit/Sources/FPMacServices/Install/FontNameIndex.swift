import Foundation
import os

final class FontNameIndex: Sendable {
    private struct State: Sendable {
        var generation: UInt64 = 0
        var fingerprint: SystemFontNameSource.Fingerprint?
        var extraStamps: [Data: InstallerPathState] = [:]
        var entries: [FontNameEntry] = []
        var fileCache: [InstallerFileStat.Identity: SystemFontNameSource.CachedFontFile] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let source: SystemFontNameSource
    init(source: SystemFontNameSource) { self.source = source }
    private func matches(_ fingerprint: SystemFontNameSource.Fingerprint, extraStamps: [Data: InstallerPathState])
        -> Bool
    {
        source.fingerprint() == fingerprint
            && extraStamps.allSatisfy { InstallerPathState(String(decoding: $0.key, as: UTF8.self)) == $0.value }
    }
    func entries() throws -> [FontNameEntry] {
        var retried = false
        while true {
            let snapshot = state.withLock { $0 }
            if !retried, let cached = snapshot.fingerprint, matches(cached, extraStamps: snapshot.extraStamps) {
                if state.withLock({ $0.generation == snapshot.generation }) { return snapshot.entries }
                continue
            }
            let rebuilt = source.buildSnapshot(reusing: retried ? [:] : snapshot.fileCache)
            // Retry enumeration and fingerprinting together. A stamp from an earlier attempt can
            // falsely validate a different set of registered files.
            let consistent = matches(rebuilt.fingerprint, extraStamps: rebuilt.extraStamps)
            guard rebuilt.stable, consistent else {
                // A later call can see the old registry fingerprint again. Do not let that
                // resurrect rejected names or overwrite another caller's newer publication.
                state.withLock { current in
                    guard current.generation == snapshot.generation else { return }
                    current.generation &+= 1
                    current.fingerprint = nil
                    current.fileCache = [:]
                    current.extraStamps = [:]
                }
                if !retried { retried = true; continue }
                if consistent, let failure = rebuilt.readFailure { throw failure }
                throw InstallError.fileSystem(operation: "read", message: String(cString: strerror(EAGAIN)))
            }
            let published = state.withLock { current in
                guard current.generation == snapshot.generation else { return false }
                current.generation &+= 1
                current.fingerprint = rebuilt.fingerprint
                current.extraStamps = rebuilt.extraStamps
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
