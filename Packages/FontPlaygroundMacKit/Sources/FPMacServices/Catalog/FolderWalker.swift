import Darwin
import Foundation

struct DiscoveredFileStamp: Hashable, Codable, Sendable {
    var size: Int64
    var mtime: Double
    var device: UInt64
    var inode: UInt64
    struct Identity: Hashable, Sendable { var device: UInt64; var inode: UInt64 }
    var identity: Identity { .init(device: device, inode: inode) }
    init(stat info: Darwin.stat) {
        size = info.st_size
        mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        device = UInt64(UInt32(bitPattern: info.st_dev)); inode = info.st_ino
    }
    init?(_ path: String) {
        var info = Darwin.stat()
        guard stat(path, &info) == 0 else { return nil }
        self.init(stat: info)
    }
    static func inside(
        _ file: URL, folder: URL, resolveIdentity: (String) -> Identity? = { Self($0)?.identity }
    ) -> Bool {
        guard let target = resolveIdentity(folder.path) else { return false }
        var parent = file.deletingLastPathComponent()
        while true {
            guard let identity = resolveIdentity(parent.path) else { return false }
            if identity == target { return true }
            let next = parent.deletingLastPathComponent()
            if next.path == parent.path { return false }
            parent = next
        }
    }
}
enum PathStatResult: Sendable {
    case regular(DiscoveredFileStamp)
    case directory(DiscoveredFileStamp)
    case other(DiscoveredFileStamp)
    case failed(status: Int32, errno: Int32)

    var stamp: DiscoveredFileStamp? {
        switch self {
        case .regular(let stamp), .directory(let stamp), .other(let stamp): stamp
        case .failed: nil
        }
    }
}
struct WalkResult: Sendable {
    var files: [URL] = []
    var rootStamp: DiscoveredFileStamp? = nil
    var skipped: [(url: URL, reason: SkipReason)] = []
    var issues: [CatalogIssue] = []
}
struct FolderWalker: Sendable {
    typealias StatFunction = @Sendable (String) -> PathStatResult
    let homeDirectory: URL
    var maxDepth: Int = 32
    var statPath: StatFunction = Self.defaultStat
    private let packages: Set<String> = [
        "app", "bundle", "framework", "photoslibrary", "plugin", "kext", "xpc", "appex",
    ]
    static func defaultStat(_ path: String) -> PathStatResult {
        var info = Darwin.stat()
        let status = stat(path, &info)
        guard status == 0 else { return .failed(status: status, errno: errno) }
        let stamp = DiscoveredFileStamp(stat: info)
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .regular(stamp)
        case S_IFDIR: return .directory(stamp)
        default: return .other(stamp)
        }
    }
    func walk(_ root: URL, reportMissingRoot: Bool) -> WalkResult {
        var result = WalkResult()
        guard root.path.hasPrefix("/") else {
            if reportMissingRoot { result.issues.append(.folderMissing(folder: root.path)) }
            return result
        }
        let rootStat = statPath(root.path)
        let rootStamp: DiscoveredFileStamp
        switch rootStat {
        case .directory(let stamp):
            result.rootStamp = stamp
            rootStamp = stamp
        case .regular(let stamp), .other(let stamp):
            result.rootStamp = stamp
            if reportMissingRoot { result.issues.append(.folderMissing(folder: root.path)) }
            return result
        case .failed(_, let code):
            if code == EACCES || code == EPERM {
                result.issues.append(.noAccess(folder: root.path))
            } else if code == ENOENT || code == ENOTDIR {
                if reportMissingRoot { result.issues.append(.folderMissing(folder: root.path)) }
            } else {
                result.issues.append(.folderUnreadable(folder: root.path, message: String(cString: strerror(code))))
            }
            return result
        }
        let excluded = ["Library/Containers", "Library/Group Containers"].map {
            homeDirectory.appendingPathComponent($0)
        }
        let excludedIDs = Set(excluded.compactMap { statPath($0.path).stamp?.identity })
        var visited: Set<DiscoveredFileStamp.Identity> = []
        func statFailed(_ path: String, _ code: Int32) {
            if code == EACCES || code == EPERM {
                result.issues.append(.noAccess(folder: path))
            } else if code != ENOENT {
                result.issues.append(.folderUnreadable(folder: path, message: String(cString: strerror(code))))
            }
        }
        func descend(_ directory: URL, stamp: DiscoveredFileStamp, depth: Int) {
            // Review L3: a subtree cut off by the depth limit or a failed stat is reported, never dropped silently.
            guard depth <= maxDepth else {
                result.issues.append(
                    .folderUnreadable(
                        folder: directory.path, message: "More than \(maxDepth) folders deep, so it was not searched."))
                return
            }
            guard !excludedIDs.contains(stamp.identity),
                !excluded.contains(where: { directory.standardizedFileURL.path == $0.standardizedFileURL.path }),
                visited.insert(stamp.identity).inserted
            else { return }
            // CRIT-5: Foundation hides AppleDouble sidecars; POSIX entries let us count them explicitly.
            guard let handle = opendir(directory.path) else {
                let code = errno
                result.issues.append(
                    code == EACCES || code == EPERM
                        ? .noAccess(folder: directory.path)
                        : .folderUnreadable(folder: directory.path, message: String(cString: strerror(code))))
                return
            }
            defer { closedir(handle) }
            var names: [(name: String, regular: Bool)] = []
            errno = 0
            while let entry = readdir(handle) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                    String(cString: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
                }
                if name != "." && name != ".." { names.append((name, entry.pointee.d_type == DT_REG)) }
                errno = 0
            }
            if errno != 0 {
                result.issues.append(
                    .folderUnreadable(folder: directory.path, message: String(cString: strerror(errno))))
            }
            for (name, regular) in names.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
                let url = directory.appendingPathComponent(name)
                if name.hasPrefix("._") { result.skipped.append((url, .appleDouble)); continue }
                let ext = url.pathExtension.lowercased()
                // POSIX directory entries can identify regular fonts without stat. Defer their
                // stamp until every root has been enumerated. Follow links and unknown types now.
                if regular && !name.hasPrefix(".") && MacServicesConstants.fontExtensions.contains(ext) {
                    result.files.append(url)
                    continue
                }
                switch statPath(url.path) {
                case .failed(_, let code):
                    statFailed(url.path, code)
                    continue
                case .directory(let entryStamp):
                    if name.hasPrefix(".") { continue }
                    guard name != "__MACOSX", !packages.contains(ext),
                        (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) != true
                    else { continue }
                    descend(url, stamp: entryStamp, depth: depth + 1)
                case .regular:
                    if name.hasPrefix(".") {
                        if MacServicesConstants.fontExtensions.contains(ext) {
                            result.skipped.append((url, .hiddenFile))
                        }
                        continue
                    }
                    if MacServicesConstants.fontExtensions.contains(ext) {
                        result.files.append(url)
                    } else if MacServicesConstants.unsupportedFontExtensions.contains(ext) {
                        result.skipped.append((url, .unsupportedFormat))
                    }
                case .other:
                    if name.hasPrefix(".") {
                        if MacServicesConstants.fontExtensions.contains(ext) {
                            result.skipped.append((url, .hiddenFile))
                        }
                        continue
                    }
                }
            }
        }
        descend(root, stamp: rootStamp, depth: 0)
        return result
    }
}
