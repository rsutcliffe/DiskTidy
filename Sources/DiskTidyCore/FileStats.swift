import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Size and date information for a file or folder tree, measured with lstat
/// so the figures match `du` (real blocks on disk, sparse files counted correctly).
public struct DiskUsage: Sendable, Equatable {
    public var allocatedBytes: Int64 = 0
    public var apparentBytes: Int64 = 0
    public var fileCount: Int = 0
    public var newestAccess: Date?
    public var newestModify: Date?
}

public enum FileStats {
    struct Info {
        var blocks: Int64, size: Int64, atime: Date, mtime: Date, isDir: Bool, isLink: Bool, isFile: Bool
    }

    static func info(_ path: String) -> Info? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        #if canImport(Darwin)
        let a = Date(timeIntervalSince1970: TimeInterval(st.st_atimespec.tv_sec))
        let m = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        #else
        let a = Date(timeIntervalSince1970: TimeInterval(st.st_atim.tv_sec))
        let m = Date(timeIntervalSince1970: TimeInterval(st.st_mtim.tv_sec))
        #endif
        let type = st.st_mode & S_IFMT
        return Info(blocks: Int64(st.st_blocks) * 512, size: Int64(st.st_size), atime: a, mtime: m,
                    isDir: type == S_IFDIR, isLink: type == S_IFLNK, isFile: type == S_IFREG)
    }

    public static func exists(_ path: String) -> Bool { info(path) != nil }
    public static func isDirectory(_ path: String) -> Bool { info(path)?.isDir ?? false }
    public static func modified(_ path: String) -> Date? { info(path)?.mtime }

    static func pooled<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(Darwin)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    /// Walks a file or folder (without following links) and totals it.
    public static func usage(of path: String) -> DiskUsage {
        var u = DiskUsage()
        func add(_ i: Info) {
            u.allocatedBytes += i.blocks
            if i.isFile { u.apparentBytes += i.size; u.fileCount += 1 }
            // Folder access times change whenever a folder is listed (including by this scan), so only files count.
            if !i.isDir, u.newestAccess.map({ i.atime > $0 }) ?? true { u.newestAccess = i.atime }
            if u.newestModify.map({ i.mtime > $0 }) ?? true { u.newestModify = i.mtime }
        }
        guard let top = info(path) else { return u }
        add(top)
        guard top.isDir, let walker = FileManager.default.enumerator(atPath: path) else { return u }
        // A pool per entry, or a large tree holds every path in memory until the walk ends.
        var more = true
        while more {
            pooled {
                guard let rel = walker.nextObject() as? String else { more = false; return }
                if let i = info(path + "/" + rel) { add(i) }
            }
        }
        return u
    }

    /// Totals several paths into one figure.
    public static func usage(of paths: [String]) -> DiskUsage {
        var total = DiskUsage()
        for p in paths {
            let u = usage(of: p)
            total.allocatedBytes += u.allocatedBytes
            total.apparentBytes += u.apparentBytes
            total.fileCount += u.fileCount
            if let a = u.newestAccess, total.newestAccess.map({ a > $0 }) ?? true { total.newestAccess = a }
            if let m = u.newestModify, total.newestModify.map({ m > $0 }) ?? true { total.newestModify = m }
        }
        return total
    }

    /// Free space on the volume holding `path`, in bytes.
    public static func freeSpace(at path: String) -> Int64 {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path)
        return (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    /// Size of the volume holding `path`, in bytes.
    public static func totalSpace(at path: String) -> Int64 {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path)
        return (attrs?[.systemSize] as? NSNumber)?.int64Value ?? 0
    }

    /// Identifier of the volume holding `path`, used to refuse backups to the same disk.
    public static func deviceID(of path: String) -> UInt64? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return UInt64(bitPattern: Int64(st.st_dev))
    }
}
