import Foundation

/// Folder sizes and free space at one moment.
public struct Snapshot: Codable, Sendable, Equatable {
    public var date: Date
    public var free: Int64
    public var sizes: [String: Int64]
    /// Cleanup item sizes by item id. Missing in history written by earlier versions.
    public var items: [String: TrackedItem]?
    /// Whether Docker answered, so that "no Docker items" is not confused with "not measured".
    public var dockerReady: Bool?
    public init(date: Date, free: Int64, sizes: [String: Int64], items: [String: TrackedItem]? = nil, dockerReady: Bool? = nil) {
        self.date = date; self.free = free; self.sizes = sizes; self.items = items; self.dockerReady = dockerReady
    }
}

public struct Growth: Sendable, Equatable, Identifiable {
    public let path: String
    public let delta: Int64
    public let size: Int64
    public var id: String { path }
}

public enum Monitor {
    public static let lowFree: Int64 = 30_000_000_000
    public static let sharpDrop: Int64 = 5_000_000_000
    static let smallestGrowth: Int64 = 100 << 20
    static let keepDays: Double = 30

    /// Folders to measure. None contains another, so nothing is counted twice.
    public static func targets(home: String) -> [String] {
        // Privacy-protected or expanded below.
        let skipHome: Set<String> = ["Library", "Code", "Pictures", "Music", "Movies", ".Trash", ".colima"]
        func children(_ dir: String, except: Set<String> = []) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
                .filter { !except.contains($0) }
                .map { dir + "/" + $0 }
                .filter { FileStats.isDirectory($0) }
        }
        let lib = home + "/Library"
        return children(home, except: skipHome)
            + children(home + "/Code")
            + children(home + "/.colima/_lima/_disks")
            + children(home + "/.colima/_lima", except: ["_disks"])
            + children(lib, except: ["Caches", "Developer", "Application Support", "Containers", "Group Containers"])
            + children(lib + "/Caches")
            + children(lib + "/Application Support")
            + children(lib + "/Developer", except: ["CoreSimulator"])
            + children(lib + "/Developer/CoreSimulator/Devices")
    }

    /// Parses `du -sk` output: "<KB>\t<path>" per line.
    public static func parseDU(_ out: String) -> [String: Int64] {
        var sizes: [String: Int64] = [:]
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            if parts.count == 2, let kb = Int64(parts[0]) { sizes[String(parts[1])] = kb * 1024 }
        }
        return sizes
    }

    /// Slow (minutes): call off the main thread. `du` exits non-zero on unreadable folders but still reports the rest.
    /// Nil when `du` timed out: a partial snapshot would look like folders had vanished.
    public static func take(home: String = NSHomeDirectory()) -> Snapshot? {
        let folders = targets(home: home)
        // Two levels down reaches the caches and Xcode data, so one walk serves both folders and items.
        let res = Shell.run("/usr/bin/nice", ["-n", "15", "/usr/bin/du", "-kx", "-d", "2"] + folders,
                            timeout: Shell.longTimeout)
        if res.timedOut { return nil }
        let measured = parseDU(res.stdout)
        let wanted = Set(folders)
        var sizes = measured.filter { wanted.contains($0.key) }
        if let swap = swapUsed() { sizes["Swap"] = swap }
        let docker = DockerScanner()
        let ready = docker.status() == .ready
        return Snapshot(date: Date(), free: FileStats.freeSpace(at: home), sizes: sizes,
                        items: trackedItems(home: home, docker: ready ? docker : nil, measured: measured),
                        dockerReady: ready)
    }

    static func swapUsed() -> Int64? {
        parseSwap(Shell.run("/usr/sbin/sysctl", ["-n", "vm.swapusage"]).stdout)
    }

    /// "total = 13312.00M  used = 12682.00M  free = 630.00M"
    public static func parseSwap(_ s: String) -> Int64? {
        let words = s.split(separator: " ")
        guard let i = words.firstIndex(of: "used"), i + 2 < words.count, words[i + 2].hasSuffix("M"),
              let mb = Double(words[i + 2].dropLast()) else { return nil }
        return Int64(mb * 1024 * 1024)
    }

    /// What grew over the last `window` seconds. Compares with the newest snapshot at least that old,
    /// or the oldest one there is.
    public static func growth(_ history: [Snapshot], window: TimeInterval) -> [Growth] {
        guard let latest = history.last, history.count > 1 else { return [] }
        guard let base = base(history, window: window) else { return [] }
        return latest.sizes.compactMap { path, size in
            let delta = size - (base.sizes[path] ?? 0)
            return delta >= smallestGrowth ? Growth(path: path, delta: delta, size: size) : nil
        }.sorted { $0.delta > $1.delta }
    }

    /// The snapshot that growth over `window` is measured from.
    public static func base(_ history: [Snapshot], window: TimeInterval) -> Snapshot? {
        guard let latest = history.last, history.count > 1 else { return nil }
        let cutoff = latest.date.addingTimeInterval(-window)
        return history.dropLast().last { $0.date <= cutoff } ?? history.first
    }

    public static let slowDrop: Int64 = 15_000_000_000

    /// How far free space has fallen over a day, when it is enough to mention. Catches a steady leak
    /// that never falls far enough between two checks.
    public static func slowFall(_ history: [Snapshot], free: Int64, threshold: Int64 = slowDrop, now: Date = Date()) -> Int64? {
        let cutoff = now.addingTimeInterval(-86400)
        guard let high = history.filter({ $0.date >= cutoff }).map(\.free).max(), high - free >= threshold else { return nil }
        return high - free
    }

    /// Messages to notify. `anchor` is the free space to measure a fall from; `previous` the last reading.
    public static func alerts(free: Int64, previous: Int64?, anchor: Int64?,
                              lowLimit: Int64 = lowFree, dropLimit: Int64 = sharpDrop) -> (messages: [String], anchor: Int64) {
        var messages: [String] = []
        var next = max(anchor ?? free, free)
        if free < lowLimit && (previous ?? .max) >= lowLimit {
            messages.append("Only \(Format.bytes(free)) free.")
        }
        if next - free >= dropLimit {
            messages.append("Free space fell by \(Format.bytes(next - free)), to \(Format.bytes(free)).")
            next = free
        }
        return (messages, next)
    }

    // MARK: History

    public static func historyFile(home: String = NSHomeDirectory()) -> String {
        home + "/Library/Application Support/DiskTidy/history.json"
    }

    public static func load(_ file: String) -> [Snapshot] {
        guard let data = FileManager.default.contents(atPath: file) else { return [] }
        return (try? JSONDecoder().decode([Snapshot].self, from: data)) ?? []
    }

    @discardableResult
    public static func append(_ snapshot: Snapshot, to file: String) -> [Snapshot] {
        let history = compact(load(file) + [snapshot], now: snapshot.date)
        save(history, to: file)
        return history
    }

    /// Keeps all snapshots from the last 7 days, and at most one snapshot per calendar day
    /// (the latest) for days 8 through `keepDays`. Drops anything older than `keepDays`.
    public static func compact(_ snapshots: [Snapshot], now: Date = Date()) -> [Snapshot] {
        let maxAge = now.addingTimeInterval(-keepDays * 86400)
        let recentCutoff = now.addingTimeInterval(-7 * 86400)
        let kept = snapshots.filter { $0.date >= maxAge }.sorted { $0.date < $1.date }
        var olderByDay: [String: Snapshot] = [:]
        var recent: [Snapshot] = []
        let cal = Calendar(identifier: .gregorian)
        for s in kept {
            if s.date >= recentCutoff {
                recent.append(s)
            } else {
                let comps = cal.dateComponents([.year, .month, .day], from: s.date)
                let key = "\(comps.year ?? 0)-\(comps.month ?? 0)-\(comps.day ?? 0)"
                olderByDay[key] = s
            }
        }
        return (olderByDay.values + recent).sorted { $0.date < $1.date }
    }

    /// Takes removed items off the newest record, so growth is right without measuring again.
    /// The record keeps its date, so the next hourly check still happens on time.
    @discardableResult
    public static func forget(_ removed: [CleanupItem], in file: String) -> [Snapshot] {
        var history = load(file)
        guard var last = history.popLast() else { return [] }
        for item in removed {
            last.items?[item.id] = nil
            // An item spread over several measured folders has no size per folder: the hourly check corrects those.
            for (folder, size) in last.sizes where !item.paths.isEmpty {
                if item.paths.allSatisfy({ $0 == folder || $0.hasPrefix(folder + "/") }) {
                    last.sizes[folder] = max(0, size - item.sizeBytes)
                } else if item.paths.contains(where: { folder.hasPrefix($0 + "/") }) {
                    last.sizes[folder] = 0
                }
            }
        }
        history.append(last)
        save(history, to: file)
        return history
    }

    /// Re-measures only `~/.colima/_lima/_disks/*` in the latest snapshot after a Docker trim.
    @discardableResult
    public static func refreshColimaDisks(home: String = NSHomeDirectory(), in file: String) -> [Snapshot] {
        var history = load(file)
        guard var last = history.popLast() else { return [] }
        let disksRoot = home + "/.colima/_lima/_disks"
        let disks = ((try? FileManager.default.contentsOfDirectory(atPath: disksRoot)) ?? [])
            .map { disksRoot + "/" + $0 }
            .filter(FileStats.isDirectory)
        guard !disks.isEmpty else { return [] }
        let res = Shell.run("/usr/bin/nice", ["-n", "15", "/usr/bin/du", "-skx"] + disks, timeout: 120)
        guard !res.timedOut else { return [] }
        for (path, size) in parseDU(res.stdout) { last.sizes[path] = size }
        history.append(last)
        save(history, to: file)
        return history
    }

    private static func save(_ history: [Snapshot], to file: String) {
        try? FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try? JSONEncoder().encode(history).write(to: URL(fileURLWithPath: file), options: .atomic)
    }
}
