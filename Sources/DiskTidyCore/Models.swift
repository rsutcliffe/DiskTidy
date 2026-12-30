import Foundation

/// How safe an item is to remove.
public enum Safety: Int, Comparable, Sendable {
    /// Rebuilt or re-downloaded automatically. Deleting loses nothing.
    case safe = 0
    /// Deleting loses something that cannot be copied out, such as a simulator's apps.
    case checkFirst = 1
    /// Holds history or data that is unlikely to be needed. Backing up first is recommended.
    case backupFirst = 2
    /// Holds data that cannot be rebuilt. Only moving to a backup is allowed.
    case moveOnly = 3

    public static func < (a: Safety, b: Safety) -> Bool { a.rawValue < b.rawValue }

    public var label: String {
        switch self {
        case .safe: return "Safe to delete"
        case .checkFirst: return "Check first"
        case .backupFirst: return "Back up first"
        case .moveOnly: return "Move only"
        }
    }

    public var allowsDelete: Bool { self != .moveOnly }
}

public enum ItemCategory: String, CaseIterable, Sendable {
    case vmImage, sessionData, appCache, appLogs, codeTranscripts, codeDebug
    case dockerImages, dockerVolumes, dockerBuildCache, dockerContainers
    case simulatorCache, simulator, simulatorRuntime, xcodeData, packageCache, editorCache, aiCache, colimaDisk

    public var title: String {
        switch self {
        case .vmImage: return "Claude Desktop VM image"
        case .sessionData: return "Claude Cowork session data"
        case .appCache: return "Claude Desktop caches"
        case .appLogs: return "Claude Desktop logs"
        case .codeTranscripts: return "Claude Code transcripts"
        case .codeDebug: return "Claude Code debug logs"
        case .dockerImages: return "Unused Docker images"
        case .dockerVolumes: return "Unused Docker volumes"
        case .dockerBuildCache: return "Docker build cache"
        case .dockerContainers: return "Stopped Docker containers"
        case .simulatorCache: return "Simulator caches"
        case .simulator: return "Simulators"
        case .simulatorRuntime: return "Simulator runtimes"
        case .xcodeData: return "Xcode build data"
        case .packageCache: return "Package caches"
        case .editorCache: return "Editor caches"
        case .aiCache: return "AI and ML caches"
        case .colimaDisk: return "Leftover Colima disks"
        }
    }

    /// SF Symbol name.
    public var symbol: String {
        switch self {
        case .vmImage: return "shippingbox"
        case .sessionData: return "tray.full"
        case .appCache: return "bolt.horizontal"
        case .appLogs: return "doc.plaintext"
        case .codeTranscripts: return "text.bubble"
        case .codeDebug: return "ladybug"
        case .dockerImages: return "square.stack.3d.up"
        case .dockerVolumes: return "cylinder.split.1x2"
        case .dockerBuildCache: return "square.3.layers.3d.down.right"
        case .dockerContainers: return "cube.transparent"
        case .simulatorCache: return "photo.stack"
        case .simulator: return "iphone"
        case .simulatorRuntime: return "opticaldisc"
        case .xcodeData: return "hammer"
        case .packageCache: return "archivebox"
        case .editorCache: return "chevron.left.forwardslash.chevron.right"
        case .aiCache: return "cpu"
        case .colimaDisk: return "externaldrive.badge.questionmark"
        }
    }
}

/// The sidebar sections of the window. Every category belongs to exactly one.
public enum Area: String, CaseIterable, Sendable {
    case simulators = "Simulators", docker = "Docker", colima = "Colima disks", claude = "Claude"
    case xcode = "Xcode", caches = "Package caches"

    public var categories: [ItemCategory] {
        switch self {
        case .simulators: return [.simulatorCache, .simulator, .simulatorRuntime]
        case .docker: return [.dockerImages, .dockerVolumes, .dockerBuildCache, .dockerContainers]
        case .colima: return [.colimaDisk]
        case .claude: return [.vmImage, .sessionData, .appCache, .appLogs, .codeTranscripts, .codeDebug]
        case .xcode: return [.xcodeData]
        case .caches: return [.packageCache, .editorCache, .aiCache]
        }
    }
}

/// What has to happen on disk (or in Docker) to remove an item.
public enum ItemKind: Hashable, Sendable {
    /// One or more filesystem paths that belong together.
    case files
    /// `refs` are the image's repo:tag names, so it can be removed and restored by name.
    case dockerImage(id: String, refs: [String])
    case dockerVolume(name: String)
    case dockerBuildCache
    case dockerContainer(id: String, name: String)
    case simulator(udid: String)
    case simulatorRuntime(id: String)
    case unavailableSimulators(udids: [String])
}

public struct CleanupItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let category: ItemCategory
    public let kind: ItemKind
    public let title: String
    /// Filesystem paths making up the item (empty for Docker items).
    public let paths: [String]
    /// Real space used on disk, in bytes.
    public let sizeBytes: Int64
    /// Space needed when backed up (for example a Docker image's full tar size including shared layers).
    /// Nil means use `sizeBytes` (or apparent bytes for files).
    public let backupSizeBytes: Int64?
    public let lastAccessed: Date?
    public let lastModified: Date?
    /// Plain-English summary of what the item contains.
    public let contents: String
    /// Why it is safe to remove, or what to be careful of.
    public let whySafe: String
    public let safety: Safety
    /// Where the item lives, for display.
    public let location: String

    public init(id: String, category: ItemCategory, kind: ItemKind = .files, title: String, paths: [String],
                sizeBytes: Int64, backupSizeBytes: Int64? = nil, lastAccessed: Date?, lastModified: Date?,
                contents: String, whySafe: String, safety: Safety, location: String) {
        self.id = id; self.category = category; self.kind = kind; self.title = title; self.paths = paths
        self.sizeBytes = sizeBytes; self.backupSizeBytes = backupSizeBytes
        self.lastAccessed = lastAccessed; self.lastModified = lastModified
        self.contents = contents; self.whySafe = whySafe; self.safety = safety; self.location = location
    }

    /// Simulators, simulator runtimes, stopped containers, Colima disks and Docker build cache can only be deleted.
    public var canBackUp: Bool {
        switch kind {
        case .simulator, .simulatorRuntime, .unavailableSimulators, .dockerBuildCache, .dockerContainer: return false
        default: return category != .colimaDisk
        }
    }

    /// Logical family identifier used for repeat-offender regrowth tracking across rotated hashes/tags.
    public var familyKey: String {
        switch kind {
        case .dockerImage(_, let refs):
            if let first = refs.first, let colon = first.lastIndex(of: ":") {
                return "docker:" + String(first[..<colon])
            }
            return id
        default:
            if category == .xcodeData, location.contains("/DerivedData/") {
                let name = (location as NSString).lastPathComponent
                if let dash = name.lastIndex(of: "-"), name[name.index(after: dash)...].count >= 10 {
                    return "xcode:" + String(name[..<dash])
                }
            }
            return id
        }
    }

    /// The same item with a different last-accessed date.
    public func withLastAccessed(_ date: Date?) -> CleanupItem {
        CleanupItem(id: id, category: category, kind: kind, title: title, paths: paths, sizeBytes: sizeBytes,
                    backupSizeBytes: backupSizeBytes, lastAccessed: date, lastModified: lastModified,
                    contents: contents, whySafe: whySafe, safety: safety, location: location)
    }
}

/// Rules that decide which Claude Code transcripts are offered for removal.
public struct TranscriptRules: Sendable, Equatable {
    /// Always keep this many of the newest sessions in each project.
    public var keepNewest: Int = 3
    /// Never offer a transcript changed within this many days.
    public var minAgeDays: Int = 14
    /// When the project's folder still exists, require this many days instead.
    public var liveProjectDays: Int = 60
    public init() {}

    public static func load(from store: UserDefaults = .standard) -> TranscriptRules {
        var r = TranscriptRules()
        func read(_ key: String, _ value: inout Int) {
            if let n = store.object(forKey: key) as? Int, n >= 0 { value = n }
        }
        read("rules.keepNewest", &r.keepNewest)
        read("rules.minAgeDays", &r.minAgeDays)
        read("rules.liveProjectDays", &r.liveProjectDays)
        return r
    }

    public func save(to store: UserDefaults = .standard) {
        store.set(keepNewest, forKey: "rules.keepNewest")
        store.set(minAgeDays, forKey: "rules.minAgeDays")
        store.set(liveProjectDays, forKey: "rules.liveProjectDays")
    }
}

/// Transcripts held back by the rules, for the summary panel.
public struct ProtectedSummary: Sendable, Equatable {
    public var reason: String
    public var count: Int
    public var bytes: Int64
}

/// Persisted user preferences for alert limits, code roots and ignored ("always keep") items.
public struct AppPreferences: Sendable, Equatable {
    public var lowFreeGB: Int = 30
    public var sharpDropGB: Int = 5
    public var slowDropGB: Int = 15
    public var backupDriveReminder: Bool = true
    public var codeRoots: [String]
    public var ignoredIDs: Set<String> = []

    public init(home: String = NSHomeDirectory(), lowFreeGB: Int = 30, sharpDropGB: Int = 5,
                slowDropGB: Int = 15, backupDriveReminder: Bool = true, codeRoots: [String]? = nil,
                ignoredIDs: Set<String> = []) {
        self.lowFreeGB = lowFreeGB
        self.sharpDropGB = sharpDropGB
        self.slowDropGB = slowDropGB
        self.backupDriveReminder = backupDriveReminder
        self.codeRoots = codeRoots ?? [home + "/Code"]
        self.ignoredIDs = ignoredIDs
    }

    public var lowFreeBytes: Int64 { Int64(max(1, lowFreeGB)) * 1_000_000_000 }
    public var sharpDropBytes: Int64 { Int64(max(1, sharpDropGB)) * 1_000_000_000 }
    public var slowDropBytes: Int64 { Int64(max(1, slowDropGB)) * 1_000_000_000 }

    public static func load(home: String = NSHomeDirectory(), from store: UserDefaults = .standard) -> AppPreferences {
        var p = AppPreferences(home: home)
        if let n = store.object(forKey: "prefs.lowFreeGB") as? Int, n > 0 { p.lowFreeGB = n }
        if let n = store.object(forKey: "prefs.sharpDropGB") as? Int, n > 0 { p.sharpDropGB = n }
        if let n = store.object(forKey: "prefs.slowDropGB") as? Int, n > 0 { p.slowDropGB = n }
        if let b = store.object(forKey: "prefs.backupDriveReminder") as? Bool { p.backupDriveReminder = b }
        if let roots = store.stringArray(forKey: "prefs.codeRoots"), !roots.isEmpty { p.codeRoots = roots }
        if let ignored = store.stringArray(forKey: "prefs.ignoredIDs") { p.ignoredIDs = Set(ignored) }
        return p
    }

    public func save(to store: UserDefaults = .standard) {
        store.set(lowFreeGB, forKey: "prefs.lowFreeGB")
        store.set(sharpDropGB, forKey: "prefs.sharpDropGB")
        store.set(slowDropGB, forKey: "prefs.slowDropGB")
        store.set(backupDriveReminder, forKey: "prefs.backupDriveReminder")
        store.set(codeRoots, forKey: "prefs.codeRoots")
        store.set(Array(ignoredIDs).sorted(), forKey: "prefs.ignoredIDs")
    }
}

/// What deleting an item costs you, for the confirmation.
public enum DeleteCost: CaseIterable, Sendable {
    case downloaded, rebuilt, lost

    public var title: String {
        switch self {
        case .downloaded: return "Downloaded again when needed"
        case .rebuilt: return "Made again on your Mac"
        case .lost: return "Cannot be got back"
        }
    }

    public var cost: String {
        switch self {
        case .downloaded: return "The next install or start that needs them is slower."
        case .rebuilt: return "The next build or launch is slower."
        case .lost: return "Cancel and use Move to Backup if you are unsure."
        }
    }

    public init(_ item: CleanupItem) {
        switch item.category {
        case _ where item.safety != .safe: self = .lost
        case .appLogs, .codeTranscripts, .codeDebug: self = .lost
        case .packageCache, .aiCache, .dockerImages, .dockerBuildCache, .vmImage, .simulatorRuntime: self = .downloaded
        default: self = .rebuilt
        }
    }
}
