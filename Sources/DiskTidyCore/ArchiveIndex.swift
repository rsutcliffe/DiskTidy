import Foundation

/// One backed-up item recorded in the offline archive catalogue.
public struct ArchiveEntry: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let sizeBytes: Int64
    /// One of `"file"`, `"dockerImage"`, or `"dockerVolume"`.
    public let kind: String

    public init(id: String, title: String, subtitle: String, sizeBytes: Int64, kind: String) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.sizeBytes = sizeBytes
        self.kind = kind
    }
}

/// One backup folder stored on an external drive, cached locally so it remains searchable when unplugged.
public struct ArchiveRecord: Identifiable, Codable, Hashable, Sendable {
    public var id: String { backupFolder }
    public let backupFolder: String
    public let driveName: String
    public let drivePath: String
    public let date: Date
    public let entries: [ArchiveEntry]

    public var totalBytes: Int64 { entries.reduce(0) { $0 + $1.sizeBytes } }

    public init(backupFolder: String, driveName: String, drivePath: String, date: Date, entries: [ArchiveEntry]) {
        self.backupFolder = backupFolder
        self.driveName = driveName
        self.drivePath = drivePath
        self.date = date
        self.entries = entries
    }
}

/// A single matching entry paired with its parent backup record.
public struct ArchiveSearchMatch: Identifiable, Hashable, Sendable {
    public var id: String { record.backupFolder + "::" + entry.id }
    public let record: ArchiveRecord
    public let entry: ArchiveEntry

    public init(record: ArchiveRecord, entry: ArchiveEntry) {
        self.record = record
        self.entry = entry
    }
}

/// Offline local catalogue of backups written to external drives so users can search what is on an unplugged drive.
public enum ArchiveIndex {
    public static func file(home: String = NSHomeDirectory()) -> String {
        home + "/Library/Application Support/DiskTidy/archive-index.json"
    }

    public static func load(_ file: String = file()) -> [ArchiveRecord] {
        guard let data = FileManager.default.contents(atPath: file) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ArchiveRecord].self, from: data)) ?? []
    }

    /// Inserts or replaces the record matching `record.backupFolder`, sorts newest first,
    /// and writes the catalogue atomically with ISO8601 dates.
    @discardableResult
    public static func upsert(_ record: ArchiveRecord, to file: String = file()) -> [ArchiveRecord] {
        var all = load(file).filter { $0.backupFolder != record.backupFolder }
        all.append(record)
        all.sort { $0.date > $1.date }

        let parent = (file as NSString).deletingLastPathComponent
        if !parent.isEmpty {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(all) {
            try? data.write(to: URL(fileURLWithPath: file), options: .atomic)
        }
        return all
    }

    /// Converts a `BackupSet` into an `ArchiveRecord` and upserts it into the catalogue.
    @discardableResult
    public static func record(from set: BackupSet, driveName: String, drivePath: String,
                              to file: String = file()) -> [ArchiveRecord] {
        let entries = set.richEntries.map { entry in
            let kind: String
            if entry.id.hasPrefix("image:") {
                kind = "dockerImage"
            } else if entry.id.hasPrefix("volume:") {
                kind = "dockerVolume"
            } else {
                kind = "file"
            }
            return ArchiveEntry(id: entry.id, title: entry.title, subtitle: entry.subtitle,
                                sizeBytes: entry.sizeBytes, kind: kind)
        }
        let rec = ArchiveRecord(backupFolder: set.folder, driveName: driveName, drivePath: drivePath,
                                date: set.date ?? Date(), entries: entries)
        return upsert(rec, to: file)
    }

    /// Case-insensitive substring match against entry titles, subtitles, and drive names.
    /// An empty query returns all entries ordered newest record first.
    public static func search(_ query: String, in records: [ArchiveRecord]) -> [ArchiveSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let sortedRecords = records.sorted { $0.date > $1.date }
        var matches: [ArchiveSearchMatch] = []

        for record in sortedRecords {
            let driveMatches = !trimmed.isEmpty && record.driveName.range(of: trimmed, options: .caseInsensitive) != nil
            for entry in record.entries {
                if trimmed.isEmpty
                    || driveMatches
                    || entry.title.range(of: trimmed, options: .caseInsensitive) != nil
                    || entry.subtitle.range(of: trimmed, options: .caseInsensitive) != nil {
                    matches.append(ArchiveSearchMatch(record: record, entry: entry))
                }
            }
        }
        return matches
    }
}
