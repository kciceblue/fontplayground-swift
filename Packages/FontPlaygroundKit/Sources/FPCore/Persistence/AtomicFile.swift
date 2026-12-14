import Foundation

public enum AtomicFile {
    public struct WriteAndCleanupError: LocalizedError {
        public let cause: any Error
        public let cleanup: POSIXError
        public init(cause: any Error, cleanup: POSIXError) {
            self.cause = cause
            self.cleanup = cleanup
        }
        public var errorDescription: String? {
            cause is CancellationError ? cleanup.localizedDescription : cause.localizedDescription
        }
    }

    /// One permit per save. The controller shares a publication lock across its background
    /// writers so a rename already in progress cannot overtake a newer save after reset.
    public final class WritePermit: @unchecked Sendable {
        private let publicationLock: NSLock
        private let stateLock = NSLock()
        private let cleanupQueue: DispatchQueue
        private let cleanupGroup = DispatchGroup()
        public enum Status: Sendable {
            case pending, cancelled, publishing, published(String), failed(any Error)
        }
        private var state = Status.pending
        private var temporary: String?
        private var removed = false
        private var cleanupError: POSIXError?
        public var status: Status {
            stateLock.withLock {
                guard let cleanupError else { return state }
                switch state {
                case .cancelled: return .failed(WriteAndCleanupError(cause: CancellationError(), cleanup: cleanupError))
                case .failed(let cause): return .failed(WriteAndCleanupError(cause: cause, cleanup: cleanupError))
                default: return state
                }
            }
        }

        public convenience init(publicationLock: NSLock = NSLock()) {
            self.init(publicationLock: publicationLock, cleanupQueue: .global(qos: .userInitiated))
        }
        package init(publicationLock: NSLock, cleanupQueue: DispatchQueue) {
            self.publicationLock = publicationLock
            self.cleanupQueue = cleanupQueue
        }

        /// Never wait for disk I/O on the caller. An already claimed rename is irreversible.
        public func cancel() {
            stateLock.withLock {
                switch state {
                case .pending: state = .cancelled
                case .failed: break  // A failed writer can still be blocked closing its handle.
                default: return
                }
                scheduleCleanupLocked()
            }
        }

        // Both cancellation and settlement claim the same optional path under the state lock.
        // No further retry can enter the group after settlement has claimed it.
        private func scheduleCleanupLocked() {
            guard let staged = temporary else { return }
            temporary = nil
            cleanupQueue.async(group: cleanupGroup) {
                self.recordCleanup(AtomicFile.removeStagedFile(staged))
            }
        }

        /// Called after the writer returns. If its unlink failed, start or join the single retry
        /// before registering the notification. The quit deadline reads status directly.
        public func waitForCleanupIfNeeded() async {
            let needsWait = stateLock.withLock {
                guard cleanupError != nil else { return false }
                scheduleCleanupLocked()
                return true
            }
            guard needsWait else { return }
            await withCheckedContinuation { continuation in
                cleanupGroup.notify(queue: .global(qos: .userInitiated)) { continuation.resume() }
            }
        }

        fileprivate func track(_ path: String) throws {
            try stateLock.withLock {
                guard temporary == nil else { throw CancellationError() }
                // Retain the path for an unlink retry if cancellation raced creation.
                temporary = path
                guard case .pending = state else { throw CancellationError() }
            }
        }

        public var isCancelled: Bool {
            stateLock.withLock {
                if case .cancelled = state { return true }
                return false
            }
        }

        /// Cancellation and the writer can both unlink the same file. Once either succeeds
        /// (including ENOENT), a late error from the other attempt is obsolete.
        fileprivate func recordCleanup(_ error: POSIXError?) {
            stateLock.withLock {
                guard !removed else { return }
                cleanupError = error
                if error == nil {
                    removed = true
                    temporary = nil
                }
            }
        }

        /// Run both source reading and the injected writer on the same background task.
        /// Record disk errors before control returns to a potentially busy main actor.
        public func writeCopy(of source: URL, using write: (Data) throws -> Void) throws {
            guard !isCancelled else { throw CancellationError() }
            do {
                let data = try Data(contentsOf: source)
                guard !isCancelled else { throw CancellationError() }
                try write(data)
            } catch {
                if !(error is CancellationError) { recordStagingFailure(error) }
                throw error
            }
        }

        fileprivate func recordStagingFailure(_ error: any Error) {
            stateLock.withLock {
                guard case .pending = state else { return }
                state = .failed(error)
            }
        }

        fileprivate func commit(to path: String, _ renameFile: () throws -> Void) throws {
            try publicationLock.withLock {
                try stateLock.withLock {
                    guard case .pending = state else { throw CancellationError() }
                    state = .publishing
                }
                do {
                    try renameFile()
                    // The destination is committed even if syncing its directory later stalls.
                    stateLock.withLock { state = .published(path) }
                } catch {
                    stateLock.withLock { state = .failed(error) }
                    throw error
                }
            }
        }
    }

    private static func removeStagedFile(_ path: String) -> POSIXError? {
        guard unlink(path) != 0 else { return nil }
        let code = errno
        guard code != ENOENT else { return nil }
        let error = POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        // A reset may already have detached the writer from its controller.
        NSLog("Could not remove a staged file at %@: %@", path, error.localizedDescription)
        return error
    }

    private static func stage(_ data: Data, at temporary: URL, permit: WritePermit?) throws {
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            permit?.recordStagingFailure(error)
            try? handle.close()
            throw error
        }
    }

    public static func write(_ data: Data, to path: String, permit: WritePermit? = nil) throws {
        if permit?.isCancelled == true { throw CancellationError() }
        let destination = URL(fileURLWithPath: path)
        let parent = destination.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        let files = FileManager.default
        var created = false
        do {
            try files.createDirectory(at: parent, withIntermediateDirectories: true)
            guard files.createFile(atPath: temporary.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            created = true
            try permit?.track(temporary.path)
            try stage(data, at: temporary, permit: permit)
            // TOOLING-2: Foundation replaceItem differs across platforms. Same-folder POSIX rename is atomic.
            func publish() throws {
                guard rename(temporary.path, destination.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            if let permit {
                try permit.commit(to: destination.path, publish)
            } else {
                try publish()
            }
        } catch {
            // Settle a disk error before cleanup or a late quit request can turn it into cancellation.
            permit?.recordStagingFailure(error)
            if created {
                let cleanupError = removeStagedFile(temporary.path)
                permit?.recordCleanup(cleanupError)
                if let cleanupError {
                    throw WriteAndCleanupError(cause: error, cleanup: cleanupError)
                }
            }
            throw error
        }
        // Review L5: sync the folder as well, so the rename itself is on disk. The new file is already in place, so a
        // folder that cannot be synced does not fail the write. No F_FULLFSYNC: drafts and the catalog cache are
        // rewritten often and can be rebuilt, which does not justify flushing the whole drive cache each time.
        let folder = open(parent.path, O_RDONLY)
        if folder >= 0 {
            _ = fsync(folder)
            close(folder)
        }
    }
}
