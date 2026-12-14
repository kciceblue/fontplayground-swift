import Foundation

public enum AtomicFile {
    public struct WriteAndCleanupError: LocalizedError {
        public let cause: any Error
        public let cleanup: POSIXError
        public var errorDescription: String? { cause.localizedDescription }
    }

    /// One permit per save. The controller shares a publication lock across its background
    /// writers so a rename already in progress cannot overtake a newer save after reset.
    public final class WritePermit: @unchecked Sendable {
        private let publicationLock: NSLock
        private let stateLock = NSLock()
        public enum Status: Sendable {
            case pending, cancelled, publishing, published(String), failed(any Error)
        }
        private var state = Status.pending
        public var status: Status { stateLock.withLock { state } }
        private var temporary: String?

        public init(publicationLock: NSLock = NSLock()) { self.publicationLock = publicationLock }

        /// Never wait for disk I/O on the caller. An already claimed rename is irreversible.
        public func cancel() {
            let staged = stateLock.withLock { () -> String? in
                guard case .pending = state else { return nil }
                state = .cancelled
                return temporary
            }
            // A save can be stuck in write or fsync past the quit deadline. Unlink its staging
            // file independently. The open descriptor remains valid until the writer closes it.
            if let staged {
                DispatchQueue.global(qos: .userInitiated).async {
                    if let error = AtomicFile.removeStagedFile(staged) { self.recordFailure(error) }
                }
            }
        }

        fileprivate func track(_ path: String) throws {
            try stateLock.withLock {
                guard case .pending = state, temporary == nil else { throw CancellationError() }
                temporary = path
            }
        }

        public var isCancelled: Bool {
            if case .cancelled = status { return true }
            return false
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

        fileprivate func recordFailure(_ error: any Error) {
            stateLock.withLock { state = .failed(error) }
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
                    recordFailure(error)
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

    private static func stage(_ data: Data, at temporary: URL) throws {
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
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
            try stage(data, at: temporary)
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
            if created, let cleanupError = removeStagedFile(temporary.path) {
                if error is CancellationError {
                    permit?.recordFailure(cleanupError)
                    throw cleanupError
                }
                let failure = WriteAndCleanupError(cause: error, cleanup: cleanupError)
                permit?.recordFailure(failure)
                throw failure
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
