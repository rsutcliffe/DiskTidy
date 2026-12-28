import Foundation

/// Simulators, Xcode data, package caches and leftover Colima disks.
public struct DeveloperScanner {
    public let home: String
    /// Folder sizes already measured, so those folders are not walked again. Dates are then unknown.
    let measured: [String: Int64]
    public init(home: String = NSHomeDirectory(), measured: [String: Int64] = [:]) { self.home = home; self.measured = measured }

    private func usage(_ path: String) -> DiskUsage {
        measured[path].map { DiskUsage(allocatedBytes: $0) } ?? FileStats.usage(of: path)
    }

    var devicesDir: String { home + "/Library/Developer/CoreSimulator/Devices" }
    var xcodeDirs: [String] { ["DerivedData", "iOS DeviceSupport", "watchOS DeviceSupport"].map { home + "/Library/Developer/Xcode/" + $0 } }
    var packageCaches: [(path: String, name: String)] {
        [(home + "/.npm/_cacache", "npm download cache"),
         (home + "/Library/pnpm/store", "pnpm package store"),
         (home + "/.cache/uv", "uv (Python) cache"),
         (home + "/Library/Caches/pip", "pip cache"),
         (home + "/Library/Caches/Homebrew", "Homebrew downloads"),
         (home + "/Library/Caches/Yarn", "Yarn cache")]
    }

    var colimaDisksDir: String { home + "/.colima/_lima/_disks" }

    /// A disk with no virtual machine, no `in_use_by` mark and no profile settings of the same name.
    public func isLeftoverDisk(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard path == colimaDisksDir + "/" + name, name == "colima" || name.hasPrefix("colima-"),
              FileStats.isDirectory(path) else { return false }
        let profile = name == "colima" ? "default" : String(name.dropFirst("colima-".count))
        return !FileStats.exists(path + "/in_use_by")
            && !FileStats.exists(home + "/.colima/_lima/" + name)
            && !FileStats.exists(home + "/.colima/" + profile)
    }

    static let smallest: Int64 = 100 * 1024 * 1024

    public struct Device {
        public let udid: String, name: String, shutdown: Bool, lastBooted: Date?
    }

    public func device(udid: String) -> Device? {
        guard let data = FileManager.default.contents(atPath: devicesDir + "/" + udid + "/device.plist"),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return nil }
        // CoreSimulator state 1 is shut down. Anything else, or unknown, counts as in use.
        return Device(udid: udid, name: plist["name"] as? String ?? udid,
                      shutdown: (plist["state"] as? Int) == 1, lastBooted: plist["lastBootedAt"] as? Date)
    }

    /// Why this developer item must not be removed right now, or nil. Checked again at delete time.
    public func refusal(for item: CleanupItem, xcodeRunning: Bool, installRunning: Bool = false) -> String? {
        switch item.kind {
        case .simulator(let udid):
            guard let d = device(udid: udid), d.shutdown else { return "\(item.title): shut the simulator down first." }
        case .files:
            if let bad = item.paths.first(where: { !isAllowed($0) }) { return "Refused: \(bad) is not a known cache folder." }
            if item.category == .simulatorCache,
               item.paths.contains(where: { device(udid: udid(in: $0))?.shutdown != true }) {
                return "\(item.title): shut the simulator down first."
            }
            if item.category == .packageCache && installRunning {
                return "\(item.title): an install or CI job is running. Try again when it has finished."
            }
            if item.category == .xcodeData && xcodeRunning { return "\(item.title): quit Xcode and any xcodebuild first." }
        default:
            return "\(item.title): not a developer item."
        }
        return nil
    }

    func udid(in path: String) -> String {
        guard path.hasPrefix(devicesDir + "/") else { return "" }
        return String(path.dropFirst(devicesDir.count + 1).prefix { $0 != "/" })
    }

    /// Only these places may be deleted from. Symbolic links anywhere on the way are refused.
    public func isAllowed(_ path: String) -> Bool {
        if path.contains("/../") || path.hasSuffix("/..") { return false }
        let inCache = packageCaches.contains { path == $0.path }
            || xcodeDirs.contains { path.hasPrefix($0 + "/") }
            || (path.hasPrefix(devicesDir + "/") && path.hasSuffix("/SnapshotCache.cachedb"))
            || isLeftoverDisk(path)
        guard inCache else { return false }
        var p = path
        while p.count > home.count {
            if FileStats.info(p)?.isLink == true { return false }
            p = (p as NSString).deletingLastPathComponent
        }
        return true
    }

    public func scan() -> [CleanupItem] { scanSimulators() + scanXcode() + scanPackageCaches() + scanColimaDisks() }

    func scanColimaDisks() -> [CleanupItem] {
        ((try? FileManager.default.contentsOfDirectory(atPath: colimaDisksDir)) ?? []).sorted().compactMap { name in
            let path = colimaDisksDir + "/" + name
            guard isLeftoverDisk(path) else { return nil }
            return item(path, category: .colimaDisk, title: name,
                        contents: "A Colima data disk whose virtual machine no longer exists. It may still hold images, volumes and test databases.",
                        why: "Nothing is using it, but deleting is permanent and Disk Tidy cannot see what is inside.",
                        safety: .checkFirst)
        }
    }

    func scanSimulators() -> [CleanupItem] {
        var out: [CleanupItem] = []
        for udid in ((try? FileManager.default.contentsOfDirectory(atPath: devicesDir)) ?? []).sorted() {
            guard let d = device(udid: udid) else { continue }
            let dir = devicesDir + "/" + udid
            let caches = snapshotCaches(dir + "/data/Library/Application Support/PRBPosterExtensionDataStore")
            let c = FileStats.usage(of: caches)
            let offerCache = c.allocatedBytes >= Self.smallest
            if offerCache {
                out.append(CleanupItem(
                    id: dir + "#cache", category: .simulatorCache, title: "\(d.name) wallpaper cache", paths: caches,
                    sizeBytes: c.allocatedBytes, lastAccessed: c.newestAccess, lastModified: c.newestModify,
                    contents: "Lock screen and wallpaper snapshots made by the simulator. It can grow by many gigabytes.",
                    whySafe: "The simulator makes new snapshots when it needs them. Your apps and their data stay. Shut the simulator down first.",
                    safety: .safe, location: dir))
            }
            let u = usage(dir)
            let rest = u.allocatedBytes - (offerCache ? c.allocatedBytes : 0)
            if rest >= 1024 * 1024 * 1024 {
                out.append(CleanupItem(
                    id: dir, category: .simulator, kind: .simulator(udid: udid), title: d.name, paths: [dir],
                    sizeBytes: rest, lastAccessed: d.lastBooted, lastModified: u.newestModify,
                    contents: "A whole iOS simulator. Last booted: \(Format.date(d.lastBooted)).",
                    whySafe: "Erasing removes every app, login and test record inside it. The simulator itself remains, empty.",
                    safety: .checkFirst, location: dir))
            }
        }
        return out
    }

    func snapshotCaches(_ root: String) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: root) else { return [] }
        var out: [String] = []
        while let rel = FileStats.pooled({ walker.nextObject() as? String }) {
            if (rel as NSString).lastPathComponent == "SnapshotCache.cachedb" {
                out.append(root + "/" + rel)
                walker.skipDescendants()
            }
        }
        return out
    }

    func scanXcode() -> [CleanupItem] {
        xcodeDirs.flatMap { root in
            ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted().compactMap { name in
                item(root + "/" + name, category: .xcodeData, title: name,
                     contents: root.hasSuffix("DerivedData") ? "Xcode build output and indexes."
                        : "Debug symbols copied from a connected device.",
                     why: root.hasSuffix("DerivedData") ? "Xcode rebuilds it on the next build, which will be slower."
                        : "Xcode copies it again the next time that device is connected.")
            }
        }
    }

    func scanPackageCaches() -> [CleanupItem] {
        packageCaches.compactMap {
            item($0.path, category: .packageCache, title: $0.name,
                 contents: "Downloaded packages kept so installs are faster.",
                 why: "Downloaded again when needed. Kept while an install or a CI job is running.")
        }
    }

    private func item(_ path: String, category: ItemCategory, title: String, contents: String, why: String,
                      safety: Safety = .safe) -> CleanupItem? {
        guard isAllowed(path), FileStats.isDirectory(path) else { return nil }
        let u = usage(path)
        guard u.allocatedBytes >= Self.smallest else { return nil }
        return CleanupItem(id: path, category: category, title: title, paths: [path], sizeBytes: u.allocatedBytes,
                           lastAccessed: u.newestAccess, lastModified: u.newestModify,
                           contents: contents, whySafe: why, safety: safety, location: path)
    }
}
