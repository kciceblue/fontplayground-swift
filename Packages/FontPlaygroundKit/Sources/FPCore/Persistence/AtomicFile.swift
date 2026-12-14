import Foundation

public enum AtomicFile {
    /// One permit per save. The controller shares a publication lock across its background
    /// writers so a rename already in progress cannot overtake a newer save after reset.
    public final class WritePermit: @unchecked Sendable {
        private let publicationLock: NSLock
        private let stateLock = NSLock()
        private enum State { case pending, cancelled, publishing }
        private var state = State.pending
        private var temporary: String?

        public init(publicationLock: NSLock = NSLock()) { self.publicationLock = publicationLock }

        /// Never wait for disk I/O on the caller. An already claimed rename is irreversible.
        public func cancel() {
            let staged = stateLock.withLock { () -> String? in
                guard state == .pending else { return nil }
                state = .cancelled
                return temporary
            }
            // A save can be stuck in write or fsync past the quit deadline. Unlink its staging
            // file independently. The open descriptor remains valid until the writer closes it.
            if let staged {
                DispatchQueue.global(qos: .userInitiated).async { _ = unlink(staged) }
            }
        }

        fileprivate func track(_ path: String) throws {
            try stateLock.withLock {
                guard state == .pending, temporary == nil else { throw CancellationError() }
                temporary = path
            }
        }

        public var isCancelled: Bool { stateLock.withLock { state == .cancelled } }

        fileprivate func commit(_ renameFile: () throws -> Void) throws {
            try publicationLock.withLock {
                try stateLock.withLock {
                    guard state == .pending else { throw CancellationError() }
                    state = .publishing
                }
                try renameFile()
            }
        }
    }

    public static func write(_ data: Data, to path: String, permit: WritePermit? = nil) throws {
        if permit?.isCancelled == true { throw CancellationError() }
        let destination = URL(fileURLWithPath: path)
        let parent = destination.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        let files = FileManager.default
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        guard files.createFile(atPath: temporary.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { _ = unlink(temporary.path) }
        try permit?.track(temporary.path)
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        // TOOLING-2: Foundation replaceItem differs across platforms; same-folder POSIX rename is atomic.
        func publish() throws {
            guard rename(temporary.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if let permit {
            try permit.commit(publish)
        } else {
            try publish()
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
