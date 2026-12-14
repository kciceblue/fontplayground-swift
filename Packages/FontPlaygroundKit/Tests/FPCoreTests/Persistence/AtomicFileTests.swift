import FPCore
import Foundation
import Testing

struct AtomicFileTests {
    private func withTemporaryDirectory(_ operation: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try operation(directory)
    }
    @Test func writesNewFile() throws {
        try withTemporaryDirectory { directory in
            let path = directory.appendingPathComponent("new.fontrecipe")
            try AtomicFile.write(Data("new".utf8), to: path.path)
            #expect(try Data(contentsOf: path) == Data("new".utf8))
        }
    }
    @Test func replacesExistingFile() throws {
        try withTemporaryDirectory { directory in
            let path = directory.appendingPathComponent("existing.fontrecipe")
            try Data("old".utf8).write(to: path)
            try AtomicFile.write(Data("replacement".utf8), to: path.path)
            #expect(try Data(contentsOf: path) == Data("replacement".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["existing.fontrecipe"])
        }
    }
    @Test func publicationRemainsCommittedAcrossLateCancellation() throws {
        try withTemporaryDirectory { directory in
            let path = directory.appendingPathComponent("Done.ttf")
            let permit = AtomicFile.WritePermit()
            try AtomicFile.write(Data("finished".utf8), to: path.path, permit: permit)
            permit.cancel()
            guard case .published(let savedPath) = permit.status else {
                Issue.record("A completed rename must survive late cancellation")
                return
            }
            #expect(savedPath == path.path && !permit.isCancelled)
            #expect(try Data(contentsOf: path) == Data("finished".utf8))
        }
    }
    @Test func cancelledWriteCannotReplaceANewerFileOrLeaveTemporaryData() throws {
        try withTemporaryDirectory { directory in
            let path = directory.appendingPathComponent("new.ttf")
            let permit = AtomicFile.WritePermit()
            permit.cancel()
            try AtomicFile.write(Data("newer".utf8), to: path.path)
            #expect(throws: CancellationError.self) {
                try AtomicFile.write(Data("old".utf8), to: path.path, permit: permit)
            }
            #expect(try Data(contentsOf: path) == Data("newer".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["new.ttf"])
        }
    }
    enum Removal: CaseIterable, Sendable { case succeeds, transientFailure, writerFailsFirst, persistentFailure }
    @Test(arguments: Removal.allCases)
    func cancellationCleansUpStagedDataWhileTheWriterIsStillBlocked(removal: Removal) throws {
        try withTemporaryDirectory { directory in
            let path = directory.appendingPathComponent("Saved.ttf")
            let original = Data("original".utf8)
            let replacement = Data("replacement".utf8)
            try AtomicFile.write(original, to: path.path)
            let publication = NSLock()
            let queue = DispatchQueue(label: "test.save.cleanup")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            if removal == .writerFailsFirst { queue.async { _ = release.wait(timeout: .now() + 15) } }
            let permit = AtomicFile.WritePermit(publicationLock: publication, cleanupQueue: queue)
            let writer = DispatchGroup()
            let files = FileManager.default
            // Block publication until the independent cancellation cleanup has run.
            try publication.withLock {
                DispatchQueue.global().async(group: writer) {
                    if removal == .persistentFailure || removal == .writerFailsFirst {
                        #expect(throws: AtomicFile.WriteAndCleanupError.self) {
                            try AtomicFile.write(replacement, to: path.path, permit: permit)
                        }
                    } else {
                        #expect(throws: CancellationError.self) {
                            try AtomicFile.write(replacement, to: path.path, permit: permit)
                        }
                    }
                }
                let deadline = ContinuousClock.now + .seconds(5)
                var staged: URL?
                repeat {
                    staged = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first {
                        $0.pathExtension == "tmp" && (try? Data(contentsOf: $0)) == replacement
                    }
                    if staged == nil { Thread.sleep(forTimeInterval: 0.005) }
                } while staged == nil && ContinuousClock.now < deadline
                let temporary = try #require(staged)
                if removal != .succeeds {
                    // Unlink must fail for a directory, even under a privileged test runner.
                    try files.removeItem(at: temporary)
                    try files.createDirectory(at: temporary, withIntermediateDirectories: false)
                }
                permit.cancel()
                if removal == .writerFailsFirst { return }
                let cleanupDeadline = ContinuousClock.now + .seconds(5)
                while files.fileExists(atPath: temporary.path), ContinuousClock.now < cleanupDeadline {
                    if case .failed = permit.status { break }
                    Thread.sleep(forTimeInterval: 0.005)
                }
                if removal != .succeeds {
                    guard case .failed = permit.status else {
                        Issue.record("The blocked cleanup was not reported")
                        return
                    }
                    if removal == .transientFailure {
                        try files.removeItem(at: temporary)
                        try replacement.write(to: temporary)
                    }
                } else {
                    #expect(!files.fileExists(atPath: temporary.path))
                }
                #expect(writer.wait(timeout: .now()) == .timedOut)
            }
            #expect(writer.wait(timeout: .now() + 5) == .success)
            #expect(try Data(contentsOf: path) == original)
            if removal == .writerFailsFirst {
                guard case .failed = permit.status else {
                    Issue.record("Expected the writer's initial unlink to fail")
                    return
                }
                let items = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                let temporary = try #require(items.first { $0.pathExtension == "tmp" })
                try files.removeItem(at: temporary)
                try replacement.write(to: temporary)
                let settled = DispatchSemaphore(value: 0)
                Task.detached {
                    await permit.waitForCleanupIfNeeded()
                    settled.signal()
                }
                #expect(settled.wait(timeout: .now() + 0.02) == .timedOut)
                release.signal()
                #expect(settled.wait(timeout: .now() + 5) == .success)
            }
            if removal == .persistentFailure {
                guard case .failed(let error) = permit.status else {
                    Issue.record("Cancellation hid the persistent cleanup failure")
                    return
                }
                let pair = try #require(error as? AtomicFile.WriteAndCleanupError)
                #expect(pair.cause is CancellationError)
                #expect(pair.localizedDescription == pair.cleanup.localizedDescription)
            } else {
                #expect(try files.contentsOfDirectory(atPath: directory.path) == ["Saved.ttf"])
                guard case .cancelled = permit.status else {
                    Issue.record("Successful cleanup should restore the cancellation outcome")
                    return
                }
            }
        }
    }
    @Test func createsMissingParentFolders() throws {
        try withTemporaryDirectory { directory in
            let path = directory.appendingPathComponent("one/two/recipe.fontrecipe")
            try AtomicFile.write(Data("nested".utf8), to: path.path)
            #expect(try Data(contentsOf: path) == Data("nested".utf8))
        }
    }
    @Test func quitCannotMaskAnEarlierReadFailure() throws {
        try withTemporaryDirectory { directory in
            let permit = AtomicFile.WritePermit()
            let source = directory.appendingPathComponent("missing.ttf")
            #expect(throws: (any Error).self) {
                try permit.writeCopy(of: source) { _ in Issue.record("No source was read") }
            }
            permit.cancel()
            guard case .failed(let error) = permit.status else {
                Issue.record("Late cancellation hid the read failure")
                return
            }
            #expect((error as NSError).code == NSFileReadNoSuchFileError)
        }
    }
    @Test func failedPublicationAndCleanupRemainDistinct() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("Saved.ttf")
            let original = Data("original".utf8), replacement = Data("new".utf8)
            try original.write(to: file)
            let lock = NSLock(), writer = DispatchGroup()
            let permit = AtomicFile.WritePermit(publicationLock: lock)
            let files = FileManager.default
            try lock.withLock {
                DispatchQueue.global().async(group: writer) {
                    #expect(throws: AtomicFile.WriteAndCleanupError.self) {
                        try AtomicFile.write(replacement, to: file.path, permit: permit)
                    }
                }
                let deadline = ContinuousClock.now + .seconds(5)
                var staged: URL?
                repeat {
                    staged = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first {
                        $0.pathExtension == "tmp" && (try? Data(contentsOf: $0)) == replacement
                    }
                    if staged == nil { Thread.sleep(forTimeInterval: 0.005) }
                } while staged == nil && ContinuousClock.now < deadline
                // A directory can neither replace an existing file nor be removed by unlink.
                let temporary = try #require(staged)
                try files.removeItem(at: temporary)
                try files.createDirectory(at: temporary, withIntermediateDirectories: false)
            }
            #expect(writer.wait(timeout: .now() + 5) == .success)
            guard case .failed(let error) = permit.status else {
                Issue.record("The failed publication was lost")
                return
            }
            let pair = try #require(error as? AtomicFile.WriteAndCleanupError)
            #expect(pair.cause is POSIXError && pair.localizedDescription == pair.cause.localizedDescription)

            // No cancellation has arrived yet. Settlement must claim the retry itself, so
            // a late quit cannot enqueue new work after an empty group has already notified.
            let items = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let staged = try #require(items.first { $0.pathExtension == "tmp" })
            try files.removeItem(at: staged)
            try replacement.write(to: staged, options: .atomic)
            let settled = DispatchSemaphore(value: 0)
            Task.detached {
                await permit.waitForCleanupIfNeeded()
                settled.signal()
            }
            #expect(settled.wait(timeout: .now() + 5) == .success)
            #expect(!files.fileExists(atPath: staged.path))
            permit.cancel()
            guard case .failed(let originalError) = permit.status else {
                Issue.record("A successful retry hid the publication failure")
                return
            }
            #expect((originalError as? POSIXError)?.code == (pair.cause as? POSIXError)?.code)
            #expect(try Data(contentsOf: file) == original)
        }
    }
    @Test func quitCannotMaskAnEarlierStagingFailure() throws {
        try withTemporaryDirectory { directory in
            let parent = directory.appendingPathComponent("parent-file")
            try Data("keep".utf8).write(to: parent)
            let target = parent.appendingPathComponent("copy.ttf").path
            let permit = AtomicFile.WritePermit()
            do {
                try AtomicFile.write(Data(), to: target, permit: permit)
                Issue.record("A file cannot contain a child")
            } catch {
                permit.cancel()
                guard case .failed(let recorded) = permit.status else {
                    Issue.record("Late cancellation hid the staging error")
                    return
                }
                #expect((recorded as NSError).domain == (error as NSError).domain)
                #expect((recorded as NSError).code == (error as NSError).code)
            }
            let cancelled = AtomicFile.WritePermit()
            cancelled.cancel()
            #expect(throws: CancellationError.self) {
                try AtomicFile.write(Data(), to: target, permit: cancelled)
            }
            #expect(cancelled.isCancelled)
            #expect(try Data(contentsOf: parent) == Data("keep".utf8))
        }
    }
    @Test func failureLeavesDestinationUntouched() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("parent-file")
            try Data("original".utf8).write(to: file)
            #expect(throws: (any Error).self) {
                try AtomicFile.write(Data(), to: file.appendingPathComponent("child").path)
            }
            #expect(try Data(contentsOf: file) == Data("original".utf8))
            let destination = directory.appendingPathComponent("existing-directory")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let inside = destination.appendingPathComponent("kept")
            try Data("kept".utf8).write(to: inside)
            #expect(throws: (any Error).self) { try AtomicFile.write(Data(), to: destination.path) }
            #expect(try Data(contentsOf: inside) == Data("kept".utf8))
            #expect(
                try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == [
                    "parent-file", "existing-directory",
                ])
        }
    }
}
