import CoreText
import Darwin
import FPCore
import FPEngineClient
import Foundation
import os

public enum SelfTest {
    public static func run(arguments: [String], environment: [String: String]) async -> Int32 {
        let options: SelfTestOptions
        do { options = try SelfTestOptions.parse(arguments) } catch {
            SelfTestOutput.error("self-test: \(error)")
            return 2
        }
        let lines = SelfTestLines()
        let runner = SelfTestRunner(
            options: options, dependencies: live(environment: environment, keep: options.keepTemporaryFiles)
        ) { line in
            lines.append(line)
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
        }
        let result = await runner.run()
        if let report = options.reportURL {
            do {
                var directory: ObjCBool = false
                guard
                    FileManager.default.fileExists(
                        atPath: report.deletingLastPathComponent().path, isDirectory: &directory),
                    directory.boolValue
                else { throw SelfTestFailure("report parent folder does not exist") }
                try AtomicFile.write(Data(lines.text.utf8), to: report.path)
            } catch { SelfTestOutput.error("self-test: couldn't write report: \(error)") }
        }
        return result.exitCode
    }

    private static func live(environment: [String: String], keep: Bool) -> SelfTestDependencies {
        let roots = SelfTestRoots()
        var injected: String?
        #if DEBUG
            injected = environment["FP_SELF_TEST_INJECT_FAILURE"]
        #endif
        return SelfTestDependencies(
            bundleInfo: {
                BundleInfo(
                    identifier: Bundle.main.bundleIdentifier,
                    shortVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                        ?? "",
                    build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")
            },
            engine: { temporary in
                let launch = try EngineLaunch.resolve(environment: environment)
                return (
                    // The headless budget covers terminal linger, SIGTERM grace and a 1 s inherited-pipe wait.
                    EngineClient(
                        configuration: .init(
                            launch: launch, temporaryDirectory: temporary,
                            timeouts: .init(terminationGrace: .milliseconds(150)))),
                    launch.source == .bundled ? .embedded : .dev
                )
            },
            availableFontURLs: { CTFontManagerCopyAvailableFontURLs() as? [URL] ?? [] },
            checkBuiltFont: BuiltFontCheck.read,
            recipeData: {
                guard let url = Bundle.module.url(forResource: "self-test", withExtension: "fontrecipe") else {
                    throw SelfTestFailure("bundled self-test recipe is missing")
                }
                return try Data(contentsOf: url)
            },
            temporaryRoot: { try roots.make(in: FileManager.default.temporaryDirectory, keep: keep) },
            helperProcessIDs: childProcessIDs, removeTemporaryRoot: { try roots.remove($0) }, injectedFailure: injected)
    }

    private static func childProcessIDs() -> Set<Int32> {
        let estimated = max(Int(proc_listchildpids(getpid(), nil, 0)), 64)
        var children = [Int32](repeating: 0, count: estimated + 64)
        let capacity = Int32(children.count * MemoryLayout<Int32>.size)
        _ = children.withUnsafeMutableBytes { proc_listchildpids(getpid(), $0.baseAddress, capacity) }
        return Set(
            children.filter { pid in
                guard pid > 0 else { return false }
                var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
                return proc_pidpath(pid, &path, UInt32(path.count)) > 0
            })
    }
}

/// The launcher exits as soon as the watchdog returns. Only disposable live runs own a
/// locked marker. The next self-test can reclaim them even if that exit cut cleanup short.
final class SelfTestRoots: Sendable {
    private let lease = OSAllocatedUnfairLock<FileHandle?>(initialState: nil)
    private let prefix = "fp-self-test-"
    private let marker = ".font-playground-cleanup"

    func make(in parent: URL, keep: Bool) throws -> URL {
        sweep(in: parent)
        try Task.checkCancellation()
        let root = parent.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        if !keep {
            let flags = O_CREAT | O_EXCL | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
            let descriptor = open(root.appendingPathComponent(marker).path, flags, 0o600)
            guard descriptor >= 0 else {
                let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                do {
                    try FileManager.default.removeItem(at: root)
                } catch {
                    AppLog.selfTest.error(
                        "Couldn't remove an unmarked self-test directory: \(error.localizedDescription, privacy: .public)"
                    )
                }
                throw error
            }
            lease.withLock { $0 = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) }
        }
        return root
    }

    func remove(_ root: URL, removeChild: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) throws
    {
        // Retain the lease marker until all payloads are gone, including nested output.
        // A failed or interrupted removal can then be resumed by the next self-test.
        let manager = FileManager.default
        for name in try manager.contentsOfDirectory(atPath: root.path) where name != marker {
            try removeChild(root.appendingPathComponent(name))
        }
        try manager.removeItem(at: root)
    }

    private func owned(_ path: String, type: mode_t) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            let code = errno
            if code != ENOENT {
                let reason = String(cString: strerror(code))
                AppLog.selfTest.error("Couldn't inspect a self-test cleanup path: \(reason, privacy: .public)")
            }
            return false
        }
        return info.st_mode & S_IFMT == type && info.st_uid == geteuid()
    }

    private func sweep(in parent: URL) {
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
            for name in names
            where name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil {
                if Task.isCancelled { return }
                let root = parent.appendingPathComponent(name, isDirectory: true)
                guard owned(root.path, type: S_IFDIR) else { continue }
                let path = root.appendingPathComponent(marker).path
                guard owned(path, type: S_IFREG) else { continue }
                let descriptor = open(path, O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
                guard descriptor >= 0 else {
                    let code = errno
                    if code != EWOULDBLOCK && code != ENOENT {
                        let reason = String(cString: strerror(code))
                        AppLog.selfTest.error("Couldn't open self-test cleanup marker: \(reason, privacy: .public)")
                    }
                    continue
                }
                defer { close(descriptor) }
                do { try remove(root) } catch {
                    AppLog.selfTest.error(
                        "Couldn't remove an abandoned self-test folder: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
        } catch {
            AppLog.selfTest.error(
                "Couldn't check abandoned self-test folders: \(error.localizedDescription, privacy: .public)")
        }
    }
}

private final class SelfTestLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var text: String { lock.withLock { lines.joined(separator: "\n") + "\n" } }
}

struct SelfTestOptions: Equatable, Sendable {
    var reportURL: URL?
    var keepTemporaryFiles = false
    var requireEmbeddedEngine = false
    var timeout: Duration = .seconds(180)
    static func parse(_ arguments: [String]) throws -> SelfTestOptions {
        var options = SelfTestOptions(), index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--self-test": break
            case "--self-test-keep": options.keepTemporaryFiles = true
            case "--require-embedded-engine": options.requireEmbeddedEngine = true
            case "--self-test-report", "--self-test-timeout":
                index += 1
                guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                    throw SelfTestUsageError(message: "missing value for \(argument)")
                }
                if argument == "--self-test-report" {
                    guard !arguments[index].isEmpty else { throw SelfTestUsageError(message: "empty report path") }
                    options.reportURL = URL(fileURLWithPath: arguments[index]).standardizedFileURL
                } else {
                    guard let seconds = Int(arguments[index]), (10...3600).contains(seconds) else {
                        throw SelfTestUsageError(message: "--self-test-timeout must be an integer from 10 to 3600")
                    }
                    options.timeout = .seconds(seconds)
                }
            default:
                if argument.hasPrefix("--self-test") {
                    throw SelfTestUsageError(message: "unknown argument \(argument)")
                }
            }
            index += 1
        }
        return options
    }
}

struct SelfTestUsageError: Error, CustomStringConvertible {
    var message: String
    var description: String { message }
}

struct SelfTestFailure: Error, CustomStringConvertible {
    var description: String
    var detail: [String: String] = [:]
    var exitCode: Int32 = 1
    init(_ message: String, detail: [String: String] = [:], exitCode: Int32 = 1) {
        description = message; self.detail = detail; self.exitCode = exitCode
    }
}

enum SelfTestStep: String, CaseIterable, Sendable {
    case environment, engine, recipe, discover, scan, forge, verify, cancel, cleanup
    var budget: Int {
        switch self {
        case .environment, .recipe: 1
        case .engine: 20
        case .discover, .cancel: 10
        case .scan: 30
        case .forge: 120
        case .verify, .cleanup: 5
        }
    }
}
enum EngineKind: String, Sendable { case embedded, dev }
struct BundleInfo: Sendable, Equatable {
    var identifier: String?
    var shortVersion: String
    var build: String
}
struct SelfTestDependencies: Sendable {
    var bundleInfo: @Sendable () -> BundleInfo
    var engine: @Sendable (URL) throws -> (any EngineRunning, EngineKind)
    var availableFontURLs: @Sendable () -> [URL]
    var checkBuiltFont: @Sendable (URL, String, String) throws -> BuiltFontCheck
    var recipeData: @Sendable () throws -> Data
    var temporaryRoot: @Sendable () throws -> URL
    var helperProcessIDs: @Sendable () -> Set<Int32>
    var removeTemporaryRoot: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    var injectedFailure: String?
}
