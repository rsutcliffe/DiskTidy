import Foundation

/// Simulators, Xcode data, package caches and leftover Colima disks.
public struct DeveloperScanner {
    public let home: String
    /// Folder sizes already measured, so those folders are not walked again. Dates are then unknown.
    let measured: [String: Int64]
    /// System-wide simulator runtimes live outside `home`, so skip them when scanning a mock home folder.
    let includeSystemRuntimes: Bool
    public init(home: String = NSHomeDirectory(), measured: [String: Int64] = [:], includeSystemRuntimes: Bool? = nil) {
        self.home = home
        self.measured = measured
        self.includeSystemRuntimes = includeSystemRuntimes ?? (home == NSHomeDirectory())
    }

    private func usage(_ path: String) -> DiskUsage {
        measured[path].map { DiskUsage(allocatedBytes: $0) } ?? FileStats.usage(of: path)
    }

    var devicesDir: String { home + "/Library/Developer/CoreSimulator/Devices" }
    var dyldCacheDir: String { home + "/Library/Developer/CoreSimulator/Caches/dyld" }
    var previewDevicesDir: String { home + "/Library/Developer/Xcode/UserData/Previews/Simulator Devices" }
    var xcodeCacheDir: String { home + "/Library/Caches/com.apple.dt.Xcode" }
    var xcodeDirs: [String] {
        ["DerivedData", "iOS DeviceSupport", "watchOS DeviceSupport", "visionOS DeviceSupport", "tvOS DeviceSupport", "iOS Device Logs"]
            .map { home + "/Library/Developer/Xcode/" + $0 }
    }
    var packageCaches: [(path: String, name: String)] {
        [(home + "/.npm/_cacache", "npm download cache"),
         (home + "/Library/pnpm/store", "pnpm package store"),
         (home + "/.cache/uv", "uv (Python) cache"),
         (home + "/Library/Caches/pip", "pip cache"),
         (home + "/Library/Caches/Homebrew", "Homebrew downloads"),
         (home + "/Library/Caches/Yarn", "Yarn cache"),
         (home + "/Library/Caches/org.swift.swiftpm", "SwiftPM package cache"),
         (home + "/Library/Caches/CocoaPods", "CocoaPods cache"),
         (home + "/.cargo/registry/cache", "Cargo crate cache"),
         (home + "/.cargo/registry/src", "Cargo extracted crates"),
         (home + "/go/pkg/mod/cache", "Go module cache"),
         (home + "/Library/Caches/go-build", "Go build cache"),
         (home + "/.bun/install/cache", "Bun package cache"),
         (home + "/.gradle/caches", "Gradle cache"),
         (home + "/Library/Caches/ms-playwright", "Playwright browsers")]
    }
    var aiCaches: [(path: String, name: String, why: String)] {
        [(home + "/.cache/huggingface", "Hugging Face model cache",
          "Downloaded model weights. Large models take time to download again."),
         (home + "/.ollama/models", "Ollama local models",
          "Local LLM weights. Deleting removes every pulled or custom model until pulled again."),
         (home + "/.cache/mlx", "MLX model cache",
          "Apple Silicon MLX model weights. Downloaded again when needed, which can take a while.")]
    }

    var editorCaches: [(path: String, name: String, appName: String)] {
        let apps: [(folder: String, appName: String)] = [
            ("Cursor", "Cursor"),
            ("Code", "VS Code"),
            ("Windsurf", "Windsurf"),
        ]
        let subdirs = ["Cache", "CachedData", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache"]
        var out: [(String, String, String)] = []
        for app in apps {
            for sub in subdirs {
                out.append((home + "/Library/Application Support/\(app.folder)/\(sub)",
                            "\(app.appName) \(sub)", app.appName))
            }
        }
        return out
    }

    public static func isEditorRunning(_ appName: String) -> Bool {
        switch appName {
        case "Cursor": return Shell.isRunning(processNamed: "Cursor")
        case "VS Code": return Shell.isRunning(processNamed: "Electron") && Shell.run(Shell.find("pgrep") ?? "/usr/bin/pgrep", ["-a", "-f", "Visual Studio Code\\.app"], timeout: 10).status != 1
        case "Windsurf": return Shell.isRunning(processNamed: "Windsurf")
        default: return false
        }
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
    public func refusal(for item: CleanupItem, xcodeRunning: Bool, installRunning: Bool = false,
                        editorRunning: (String) -> Bool = { DeveloperScanner.isEditorRunning($0) }) -> String? {
        switch item.kind {
        case .simulator(let udid):
            guard let d = device(udid: udid), d.shutdown else { return "\(item.title): shut the simulator down first." }
        case .simulatorRuntime, .unavailableSimulators:
            if xcodeRunning { return "\(item.title): quit Xcode and any xcodebuild first." }
            if hasAnyBootedSimulator() { return "\(item.title): shut down booted simulators first." }
        case .files:
            if let bad = item.paths.first(where: { !isAllowed($0) }) { return "Refused: \(bad) is not a known cache folder." }
            if item.category == .simulatorCache {
                if item.paths.contains(where: { $0.hasPrefix(devicesDir + "/") && device(udid: udid(in: $0))?.shutdown != true }) {
                    return "\(item.title): shut the simulator down first."
                }
                if item.paths.contains(where: { $0 == previewDevicesDir || $0 == dyldCacheDir }) && xcodeRunning {
                    return "\(item.title): quit Xcode and any xcodebuild first."
                }
            }
            if item.category == .packageCache && installRunning {
                return "\(item.title): an install or CI job is running. Try again when it has finished."
            }
            if item.category == .editorCache {
                for entry in editorCaches where item.paths.contains(entry.path) {
                    if editorRunning(entry.appName) {
                        return "\(item.title): quit \(entry.appName) first."
                    }
                }
            }
            if item.category == .xcodeData && xcodeRunning { return "\(item.title): quit Xcode and any xcodebuild first." }
        default:
            return "\(item.title): not a developer item."
        }
        return nil
    }

    func hasAnyBootedSimulator() -> Bool {
        for udid in ((try? FileManager.default.contentsOfDirectory(atPath: devicesDir)) ?? []) {
            if let d = device(udid: udid), !d.shutdown { return true }
        }
        return false
    }

    func udid(in path: String) -> String {
        guard path.hasPrefix(devicesDir + "/") else { return "" }
        return String(path.dropFirst(devicesDir.count + 1).prefix { $0 != "/" })
    }

    /// Only these places may be deleted from. Symbolic links anywhere on the way are refused.
    public func isAllowed(_ path: String) -> Bool {
        if path.contains("/../") || path.hasSuffix("/..") { return false }
        let inCache = packageCaches.contains { path == $0.path }
            || editorCaches.contains { path == $0.path }
            || aiCaches.contains { path == $0.path }
            || path == xcodeCacheDir
            || path == dyldCacheDir
            || path == previewDevicesDir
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

    public func scan() -> [CleanupItem] {
        scanSimulators() + scanSimulatorRuntimes() + scanUnavailableSimulators() + scanXcode()
            + scanPackageCaches() + scanEditorCaches() + scanAICaches() + scanColimaDisks()
    }

    public func scanColimaDisks() -> [CleanupItem] {
        ((try? FileManager.default.contentsOfDirectory(atPath: colimaDisksDir)) ?? []).sorted().compactMap { name in
            let path = colimaDisksDir + "/" + name
            guard isLeftoverDisk(path) else { return nil }
            return item(path, category: .colimaDisk, title: name,
                        contents: "A Colima data disk whose virtual machine no longer exists. It may still hold images, volumes and test databases.",
                        why: "Nothing is using it, but deleting is permanent and Disk Tidy cannot see what is inside.",
                        safety: .checkFirst)
        }
    }

    public func scanSimulators() -> [CleanupItem] {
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
        if let dyld = item(dyldCacheDir, category: .simulatorCache, title: "Simulator dyld shared cache",
                           contents: "Compiled dynamic-linker caches built for simulator runtimes.",
                           why: "Rebuilt automatically the next time a simulator boots.") {
            out.append(dyld)
        }
        if let previews = item(previewDevicesDir, category: .simulatorCache, title: "SwiftUI Preview simulators",
                               contents: "Dedicated simulator devices used by Xcode's SwiftUI Canvas previews.",
                               why: "Xcode recreates them automatically when you next open a SwiftUI preview.") {
            out.append(previews)
        }
        return out
    }

    /// Parses `xcrun simctl runtime list -j` output into `CleanupItem`s.
    public static func parseSimulatorRuntimes(_ data: Data) -> [CleanupItem] {
        guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: [String: Any]] else { return [] }
        var out: [CleanupItem] = []
        for (id, info) in dict {
            let isInternal = info["isInternal"] as? Bool ?? false
            let deletable = info["deletable"] as? Bool ?? true
            guard !isInternal, deletable else { continue }
            let size = (info["sizeBytes"] as? NSNumber)?.int64Value ?? 0
            guard size >= smallest else { continue }
            let platform = info["platformIdentifier"] as? String ?? ""
            let shortPlatform = platform.split(separator: ".").last.map(String.init) ?? "Simulator"
            let version = info["version"] as? String ?? ""
            let build = info["build"] as? String ?? ""
            let title = [shortPlatform, version, build.isEmpty ? "" : "(\(build))"].filter { !$0.isEmpty }.joined(separator: " ")
            let lastUsed = (info["lastUsedAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            out.append(CleanupItem(
                id: "simruntime:" + id, category: .simulatorRuntime, kind: .simulatorRuntime(id: id),
                title: title.isEmpty ? id : title, paths: [], sizeBytes: size,
                lastAccessed: lastUsed, lastModified: lastUsed,
                contents: "An installed simulator OS runtime image used by Xcode.",
                whySafe: "Deleting removes this OS version from Xcode until downloaded again (8 to 10 GB).",
                safety: .checkFirst, location: "Simulator runtime \(id)"))
        }
        return out.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    public func scanSimulatorRuntimes() -> [CleanupItem] {
        guard includeSystemRuntimes, FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun") else { return [] }
        let res = Shell.run("/usr/bin/xcrun", ["simctl", "runtime", "list", "-j"], timeout: 20)
        guard res.ok, let data = res.stdout.data(using: .utf8) else { return [] }
        return Self.parseSimulatorRuntimes(data)
    }

    /// Parses `xcrun simctl list devices unavailable -j` output and measures the unavailable devices.
    public func parseUnavailableSimulators(_ data: Data) -> [CleanupItem] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let devicesByRuntime = root["devices"] as? [String: [[String: Any]]] else { return [] }
        var udids: [String] = []
        var total: Int64 = 0
        for (_, list) in devicesByRuntime {
            for entry in list {
                guard let udid = entry["udid"] as? String else { continue }
                let dir = devicesDir + "/" + udid
                if FileStats.exists(dir) {
                    udids.append(udid)
                    total += FileStats.usage(of: dir).allocatedBytes
                }
            }
        }
        guard !udids.isEmpty, total >= Self.smallest else { return [] }
        return [CleanupItem(
            id: "simulators:unavailable", category: .simulator, kind: .unavailableSimulators(udids: udids.sorted()),
            title: "Unavailable simulators (\(udids.count))", paths: [], sizeBytes: total,
            lastAccessed: nil, lastModified: nil,
            contents: "Orphaned simulators whose OS runtime is no longer installed on this Mac.",
            whySafe: "These simulators cannot boot anymore. Removing them with simctl delete unavailable frees their disk space safely.",
            safety: .safe, location: devicesDir)]
    }

    public func scanUnavailableSimulators() -> [CleanupItem] {
        guard includeSystemRuntimes, FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun") else { return [] }
        let res = Shell.run("/usr/bin/xcrun", ["simctl", "list", "devices", "unavailable", "-j"], timeout: 20)
        guard res.ok, let data = res.stdout.data(using: .utf8) else { return [] }
        return parseUnavailableSimulators(data)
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

    public func scanXcode() -> [CleanupItem] {
        var out: [CleanupItem] = xcodeDirs.flatMap { root in
            ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted().compactMap { name in
                let isDerived = root.hasSuffix("DerivedData")
                let isLogs = root.hasSuffix("iOS Device Logs")
                return item(root + "/" + name, category: .xcodeData, title: name,
                            contents: isDerived ? "Xcode build output and indexes."
                                : (isLogs ? "Crash logs copied from a connected device." : "Debug symbols copied from a connected device."),
                            why: isDerived ? "Xcode rebuilds it on the next build, which will be slower."
                                : (isLogs ? "Diagnostic logs only. Xcode copies new logs when a device connects."
                                   : "Xcode copies it again the next time that device is connected."))
            }
        }
        if let cache = item(xcodeCacheDir, category: .xcodeData, title: "Xcode app cache",
                            contents: "General caches stored by Xcode.",
                            why: "Rebuilt automatically by Xcode when needed.") {
            out.append(cache)
        }
        return out
    }

    public func scanPackageCaches() -> [CleanupItem] {
        packageCaches.compactMap {
            item($0.path, category: .packageCache, title: $0.name,
                 contents: "Downloaded packages kept so installs are faster.",
                 why: "Downloaded again when needed. Kept while an install or a CI job is running.")
        }
    }

    public func scanEditorCaches() -> [CleanupItem] {
        editorCaches.compactMap {
            item($0.path, category: .editorCache, title: $0.name,
                 contents: "Temporary browser and compiled asset cache created by \($0.appName).",
                 why: "Rebuilt automatically by \($0.appName). Settings, extensions and workspaces are never touched.")
        }
    }

    public func scanAICaches() -> [CleanupItem] {
        aiCaches.compactMap {
            item($0.path, category: .aiCache, title: $0.name,
                 contents: "Cached local AI models and weights.",
                 why: $0.why, safety: .checkFirst)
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
