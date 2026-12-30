import Foundation

/// The size of one cleanup item at the time of a check.
public struct TrackedItem: Codable, Sendable, Equatable {
    public var title: String
    public var bytes: Int64
    public var familyKey: String?
    public init(title: String, bytes: Int64, familyKey: String? = nil) {
        self.title = title; self.bytes = bytes; self.familyKey = familyKey
    }
}

/// Something you removed, kept so that its return can be recognised and shown in History. Stays on this Mac.
public struct Cleanup: Identifiable, Codable, Sendable, Equatable {
    public var id: String { "\(date.timeIntervalSince1970)-\(itemID)" }
    public var date: Date
    public var itemID: String
    public var familyKey: String?
    public var title: String
    public var bytes: Int64
    public var action: String
    public var backupFolder: String?
    public init(date: Date, itemID: String, familyKey: String? = nil, title: String, bytes: Int64, action: String, backupFolder: String? = nil) {
        self.date = date; self.itemID = itemID; self.familyKey = familyKey; self.title = title
        self.bytes = bytes; self.action = action; self.backupFolder = backupFolder
    }

    public static func file(home: String = NSHomeDirectory()) -> String {
        home + "/Library/Application Support/DiskTidy/cleanups.json"
    }

    public static func load(_ file: String) -> [Cleanup] {
        guard let data = FileManager.default.contents(atPath: file) else { return [] }
        return (try? JSONDecoder().decode([Cleanup].self, from: data)) ?? []
    }

    public static func record(_ new: [Cleanup], to file: String, now: Date = Date()) {
        guard !new.isEmpty else { return }
        let all = load(file).filter { $0.date >= now.addingTimeInterval(-365 * 86400) } + new
        try? FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: URL(fileURLWithPath: file), options: .atomic)
    }

    /// Set when an item (or another version in its logical family, such as a newer Docker tag
    /// or regenerated DerivedData hash) has grown back to half of what you removed, and at least 1 GB.
    public static func regrowth(of id: String, familyKey: String? = nil, bytes: Int64, in cleanups: [Cleanup], now: Date = Date()) -> String? {
        let matching = cleanups.filter { c in
            if c.itemID == id { return true }
            if let key = familyKey, key != id, c.familyKey == key { return true }
            return false
        }
        guard let last = matching.max(by: { $0.date < $1.date }),
              bytes >= max(last.bytes / 2, 1 << 30) else { return nil }
        let days = max(0, Int(now.timeIntervalSince(last.date)) / 86400)
        let when = days == 0 ? "less than a day" : "\(days) day\(days == 1 ? "" : "s")"
        return "Back to \(Format.bytes(bytes)), \(when) after you cleared it"
    }
}

/// What most likely took the space.
public struct Cause: Sendable, Equatable {
    /// Nil when only a folder could be named.
    public var itemID: String?
    public var message: String
}

extension Monitor {
    /// Items that grew between two checks, largest first.
    static func itemGrowth(_ before: Snapshot, _ after: Snapshot) -> [(id: String, title: String, delta: Int64)] {
        guard let old = before.items, let new = after.items else { return [] }
        // Docker may simply have been stopped last time, which would make everything in it look new.
        // History written before `dockerReady` existed can only be judged by what it holds.
        let hadDocker = before.dockerReady ?? old.keys.contains {
            $0.hasPrefix("image:") || $0.hasPrefix("volume:") || $0.hasPrefix("container:") || $0 == "buildcache"
        }
        return new.compactMap { id, item in
            if !hadDocker && (id.hasPrefix("image:") || id.hasPrefix("volume:") || id.hasPrefix("container:") || id == "buildcache") { return nil }
            let delta = item.bytes - (old[id]?.bytes ?? 0)
            return delta >= smallestGrowth ? (id, item.title, delta) : nil
        }.sorted { $0.delta > $1.delta }
    }

    /// The item behind the growth of a folder, or nil when no item accounts for at least half of it.
    public static func itemID(behind path: String, delta: Int64, from before: Snapshot, to after: Snapshot) -> String? {
        let inside = itemGrowth(before, after).filter {
            $0.id == path || $0.id == path + "#cache" || $0.id.hasPrefix(path + "/")
        }
        return inside.first { $0.delta >= delta / 2 }?.id
    }

    public static func cause(from before: Snapshot, to after: Snapshot, cleanups: [Cleanup]) -> Cause? {
        let folder = growth([before, after], window: 0).first { $0.path != "Swap" }
        if let item = itemGrowth(before, after).first, item.delta >= (folder?.delta ?? 0) / 2 {
            var message = "\(item.title) grew by \(Format.bytes(item.delta))."
            let tracked = after.items?[item.id]
            if let again = Cleanup.regrowth(of: item.id, familyKey: tracked?.familyKey, bytes: tracked?.bytes ?? 0, in: cleanups, now: after.date) {
                message += " \(again)."
            }
            return Cause(itemID: item.id, message: message)
        }
        return folder.map { Cause(itemID: nil, message: "\(($0.path as NSString).abbreviatingWithTildeInPath) grew by \(Format.bytes($0.delta)).") }
    }

    /// Sizes of the items worth tracking. Claude Code transcripts are left out: reading them
    /// every hour would disturb their access dates.
    public static func trackedItems(home: String = NSHomeDirectory(), docker: DockerScanner? = DockerScanner(),
                                    measured: [String: Int64] = [:]) -> [String: TrackedItem] {
        let claude = ClaudeScanner(home: home, measured: measured)
        var items = claude.scanVM() + claude.scanSessionData() + claude.scanCaches() + claude.scanLogs()
        items += DeveloperScanner(home: home, measured: measured).scan()
        if let docker, docker.status() == .ready { items += docker.scan() }
        return Dictionary(items.filter { $0.sizeBytes > 0 }.map {
            ($0.id, TrackedItem(title: $0.title, bytes: $0.sizeBytes, familyKey: $0.familyKey))
        }, uniquingKeysWith: { a, _ in a })
    }
}
