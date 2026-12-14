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
    @Test func cancellationUnlinksStagedDataWhileTheWriterIsStillBlocked() throws {
        try withTemporaryDirectory { directory in
            let path = directory.appendingPathComponent("Saved.ttf")
            let original = Data("original".utf8)
            let replacement = Data("replacement".utf8)
            try AtomicFile.write(original, to: path.path)
            let publication = NSLock()
            let permit = AtomicFile.WritePermit(publicationLock: publication)
            let writer = DispatchGroup()
            let files = FileManager.default
            // Keep the writer away from rename and its cleanup defer until cancellation has removed the file.
            try publication.withLock {
                DispatchQueue.global().async(group: writer) {
                    #expect(throws: CancellationError.self) {
                        try AtomicFile.write(replacement, to: path.path, permit: permit)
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
                permit.cancel()
                let temporary = try #require(staged)
                let cleanupDeadline = ContinuousClock.now + .seconds(5)
                while files.fileExists(atPath: temporary.path), ContinuousClock.now < cleanupDeadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }
                #expect(!files.fileExists(atPath: temporary.path))
                #expect(writer.wait(timeout: .now()) == .timedOut)
            }
            #expect(writer.wait(timeout: .now() + 5) == .success)
            #expect(try Data(contentsOf: path) == original)
            #expect(try files.contentsOfDirectory(atPath: directory.path) == ["Saved.ttf"])
        }
    }
    @Test func createsMissingParentFolders() throws {
        try withTemporaryDirectory { directory in
            let path = directory.appendingPathComponent("one/two/recipe.fontrecipe")
            try AtomicFile.write(Data("nested".utf8), to: path.path)
            #expect(try Data(contentsOf: path) == Data("nested".utf8))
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
