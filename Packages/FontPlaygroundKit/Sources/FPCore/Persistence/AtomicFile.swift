import Foundation

public enum AtomicFile {
    /// One permit per save. The controller shares a publication lock across its background
    /// writers so a rename already in progress cannot overtake a newer save after reset.
    public final class WritePermit: @unchecked Sendable {
        private let publicationLock: NSLock
        private let stateLock = NSLock()
        private enum State { case pending, cancelled, publishing }
        private var state = State.pending

        public init(publicationLock: NSLock = NSLock()) { self.publicationLock = publicationLock }

        /// Never wait for disk I/O on the caller. An already claimed rename is irreversible.
        public func cancel() {
            stateLock.withLock {
                if state == .pending { state = .cancelled }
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
        let destination = URL(fileURLWithPath: path)
        let parent = destination.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        let files = FileManager.default
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        guard files.createFile(atPath: temporary.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? files.removeItem(at: temporary) }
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
