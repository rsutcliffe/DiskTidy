import Foundation

/// Structured backup manifest (`manifest.json`) written beside `MANIFEST.txt` and `RESTORE.txt`.
/// Stores human-readable titles, byte sizes, and SHA-256 hashes so backups can be inspected
/// and verified at any time.
public struct BackupManifest: Codable, Sendable, Equatable {
    public struct FileEntry: Codable, Sendable, Equatable {
        public var path: String
        public var title: String
        public var sizeBytes: Int64
        /// SHA-256 hex digest for single files, or nil for directories (verified file-by-file via `fileHashes`).
        public var sha256: String?
        /// Relative path -> SHA-256 hex digest for regular files inside a backed-up folder.
        public var fileHashes: [String: String]?
        /// Optional archive filename under `<backup>/archives/` used when a folder with symlinks
        /// is backed up onto a filesystem (such as ExFAT) that cannot store POSIX symbolic links.
        public var archiveFile: String?

        public init(path: String, title: String, sizeBytes: Int64, sha256: String? = nil,
                    fileHashes: [String: String]? = nil, archiveFile: String? = nil) {
            self.path = path; self.title = title; self.sizeBytes = sizeBytes
            self.sha256 = sha256; self.fileHashes = fileHashes; self.archiveFile = archiveFile
        }
    }

    public struct DockerImageEntry: Codable, Sendable, Equatable {
        public var title: String
        public var imageID: String
        /// Filename relative to `<backup>/docker-images/`.
        public var file: String
        public var sizeBytes: Int64
        public var sha256: String?

        public init(title: String, imageID: String, file: String, sizeBytes: Int64, sha256: String? = nil) {
            self.title = title; self.imageID = imageID; self.file = file; self.sizeBytes = sizeBytes; self.sha256 = sha256
        }
    }

    public struct DockerVolumeEntry: Codable, Sendable, Equatable {
        public var name: String
        /// Filename relative to `<backup>/docker-volumes/`.
        public var file: String
        public var sizeBytes: Int64
        public var sha256: String?

        public init(name: String, file: String, sizeBytes: Int64, sha256: String? = nil) {
            self.name = name; self.file = file; self.sizeBytes = sizeBytes; self.sha256 = sha256
        }
    }

    public var version: Int = 2
    public var date: Date
    public var files: [FileEntry] = []
    public var dockerImages: [DockerImageEntry] = []
    public var dockerVolumes: [DockerVolumeEntry] = []

    public init(date: Date = Date(), files: [FileEntry] = [], dockerImages: [DockerImageEntry] = [], dockerVolumes: [DockerVolumeEntry] = []) {
        self.date = date; self.files = files; self.dockerImages = dockerImages; self.dockerVolumes = dockerVolumes
    }

    public func write(to folder: String) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(self)
        try data.write(to: URL(fileURLWithPath: folder + "/manifest.json"), options: .atomic)
    }

    public static func load(from folder: String) -> BackupManifest? {
        guard let data = FileManager.default.contents(atPath: folder + "/manifest.json") else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(BackupManifest.self, from: data)
    }
}
