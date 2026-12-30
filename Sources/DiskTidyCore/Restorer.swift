import Foundation

/// One entry inside a `BackupSet` with display title, size and optional SHA-256 hash.
public struct BackupEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let sizeBytes: Int64
    public let sha256: String?
    public let fileHashes: [String: String]?
    /// Archive filename under `<backup>/archives/` when backed up as a tar to preserve symlinks on ExFAT.
    public let archiveFile: String?

    public init(id: String, title: String, subtitle: String, sizeBytes: Int64, sha256: String? = nil,
                fileHashes: [String: String]? = nil, archiveFile: String? = nil) {
        self.id = id; self.title = title; self.subtitle = subtitle
        self.sizeBytes = sizeBytes; self.sha256 = sha256; self.fileHashes = fileHashes; self.archiveFile = archiveFile
    }
}

/// One backup made by `Cleaner.moveToBackup`, read back from `manifest.json` or `MANIFEST.txt`.
public struct BackupSet: Identifiable, Hashable, Sendable {
    public var id: String { folder }
    public let folder: String
    public let date: Date?
    /// Original absolute paths that were copied under `<folder>/files`.
    public let files: [String]
    public let dockerImages: [(title: String, file: String)]
    public let dockerVolumes: [(name: String, file: String)]
    /// Rich entry metadata (populated from `manifest.json` or measured on demand for legacy `MANIFEST.txt`).
    public let richEntries: [BackupEntry]

    public init(folder: String, date: Date?, files: [String],
                dockerImages: [(title: String, file: String)],
                dockerVolumes: [(name: String, file: String)],
                richEntries: [BackupEntry]? = nil) {
        self.folder = folder; self.date = date; self.files = files
        self.dockerImages = dockerImages; self.dockerVolumes = dockerVolumes
        self.richEntries = richEntries ?? (
            files.map { BackupEntry(id: $0, title: ($0 as NSString).lastPathComponent, subtitle: ($0 as NSString).abbreviatingWithTildeInPath, sizeBytes: 0) }
            + dockerImages.map { BackupEntry(id: "image:" + $0.file, title: "Docker image " + $0.title, subtitle: ($0.file as NSString).lastPathComponent, sizeBytes: 0) }
            + dockerVolumes.map { BackupEntry(id: "volume:" + $0.name, title: "Docker volume " + $0.name, subtitle: ($0.file as NSString).lastPathComponent, sizeBytes: 0) }
        )
    }

    public var itemCount: Int { files.count + dockerImages.count + dockerVolumes.count }
    public var totalBytes: Int64 { richEntries.reduce(0) { $0 + $1.sizeBytes } }

    /// One thing in the backup that can be restored on its own.
    public var entries: [(id: String, title: String)] {
        files.map { ($0, $0) }
            + dockerImages.map { ("image:" + $0.file, "Docker image " + $0.title) }
            + dockerVolumes.map { ("volume:" + $0.name, "Docker volume " + $0.name) }
    }

    /// The same backup holding only the chosen entries.
    public func selecting(_ ids: Set<String>) -> BackupSet {
        BackupSet(folder: folder, date: date, files: files.filter(ids.contains),
                  dockerImages: dockerImages.filter { ids.contains("image:" + $0.file) },
                  dockerVolumes: dockerVolumes.filter { ids.contains("volume:" + $0.name) },
                  richEntries: richEntries.filter { ids.contains($0.id) })
    }

    public static func == (a: BackupSet, b: BackupSet) -> Bool { a.folder == b.folder }
    public func hash(into h: inout Hasher) { h.combine(folder) }
}

public struct RestoreReport: Sendable {
    public var restored: [String] = []
    /// Left alone on purpose, such as something already at the original location.
    public var skipped: [String] = []
    public var failures: [String] = []
    public var bytesRestored: Int64 = 0
    public init() {}
}

public struct VerifyReport: Sendable {
    public var verified: Int = 0
    public var unhashed: Int = 0
    public var failures: [String] = []
    public var ok: Bool { failures.isEmpty }
    public init() {}
}

public enum RestoreError: Error, CustomStringConvertible {
    case notEnoughSpace(need: Int64, free: Int64)
    public var description: String {
        switch self {
        case .notEnoughSpace(let n, let f): return "Restoring needs \(Format.bytes(n)) but your Mac has \(Format.bytes(f)) free."
        }
    }
}

/// Puts a backup back where it came from. It never overwrites anything already at the
/// original location, checks every restored byte against the backup, and never deletes the backup.
public final class Restorer {
    public let home: String
    public let docker: String?
    public let shell: any ShellRunning
    public var log: (String) -> Void = { _ in }
    /// Bytes handled and bytes to handle while restoring files. Copying and checking each count once.
    public var progress: (Int64, Int64) -> Void = { _, _ in }
    public var isCancelled: () -> Bool = { false }
    public var claudeDesktopRunning: () -> Bool = { Shell.isRunning(processNamed: "Claude") }
    public var claudeCodeRunning: () -> Bool = { Shell.isClaudeCodeRunning() }
    public var xcodeRunning: () -> Bool = { Shell.isRunning(processNamed: "Xcode") || Shell.isRunning(processNamed: "xcodebuild") }
    public var installRunning: () -> Bool = { Shell.isInstallRunning() }

    private let developer: DeveloperScanner
    private var handled: Int64 = 0, toHandle: Int64 = 0

    public init(home: String = NSHomeDirectory(), docker: String? = Shell.find("docker"), shell: any ShellRunning = SystemShell()) {
        self.home = home; self.docker = docker; self.shell = shell
        self.developer = DeveloperScanner(home: home)
    }

    // MARK: Find

    /// Backups under `<destination>/DiskTidyBackup`, newest first. `destination` may be the drive or that folder.
    public static func findBackups(in destination: String) -> [BackupSet] {
        let root = (destination as NSString).lastPathComponent == "DiskTidyBackup" ? destination : destination + "/DiskTidyBackup"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted(by: >)
        return names.compactMap { parse(folder: root + "/" + $0) }
    }

    static func parse(folder: String) -> BackupSet? {
        if let manifest = BackupManifest.load(from: folder) {
            let files = manifest.files.map(\.path)
            let images = manifest.dockerImages.map { ($0.title, folder + "/docker-images/" + ($0.file as NSString).lastPathComponent) }
            let volumes = manifest.dockerVolumes.map { ($0.name, folder + "/docker-volumes/" + ($0.file as NSString).lastPathComponent) }
            let rich = manifest.files.map {
                BackupEntry(id: $0.path, title: $0.title, subtitle: ($0.path as NSString).abbreviatingWithTildeInPath,
                            sizeBytes: $0.sizeBytes, sha256: $0.sha256, fileHashes: $0.fileHashes, archiveFile: $0.archiveFile)
            } + manifest.dockerImages.map { img in
                let full = folder + "/docker-images/" + (img.file as NSString).lastPathComponent
                return BackupEntry(id: "image:" + full, title: "Docker image " + img.title, subtitle: img.file,
                                   sizeBytes: img.sizeBytes, sha256: img.sha256)
            } + manifest.dockerVolumes.map { vol in
                BackupEntry(id: "volume:" + vol.name, title: "Docker volume " + vol.name, subtitle: vol.file,
                            sizeBytes: vol.sizeBytes, sha256: vol.sha256)
            }
            return BackupSet(folder: folder, date: manifest.date, files: files,
                             dockerImages: images, dockerVolumes: volumes, richEntries: rich)
        }

        guard let text = try? String(contentsOfFile: folder + "/MANIFEST.txt", encoding: .utf8) else { return nil }
        var files: [String] = [], images: [(String, String)] = [], volumes: [(String, String)] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) {
            if line.hasPrefix("/") { files.append(line); continue }
            guard let arrow = line.range(of: " -> ", options: .backwards) else { continue }
            let head = String(line[..<arrow.lowerBound])
            let file = String(line[arrow.upperBound...])
            if head.hasPrefix("docker image ") {
                images.append((String(head.dropFirst("docker image ".count)),
                               folder + "/docker-images/" + (file as NSString).lastPathComponent))
            } else if head.hasPrefix("docker volume ") {
                volumes.append((String(head.dropFirst("docker volume ".count)),
                                folder + "/docker-volumes/" + (file as NSString).lastPathComponent))
            }
        }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "yyyyMMdd_HHmmss"
        let filesRoot = folder + "/files"
        let rich = files.map { p in
            BackupEntry(id: p, title: (p as NSString).lastPathComponent,
                        subtitle: (p as NSString).abbreviatingWithTildeInPath,
                        sizeBytes: FileStats.usage(of: filesRoot + p).apparentBytes)
        } + images.map { title, path in
            BackupEntry(id: "image:" + path, title: "Docker image " + title,
                        subtitle: (path as NSString).lastPathComponent,
                        sizeBytes: FileStats.info(path)?.size ?? 0)
        } + volumes.map { name, path in
            BackupEntry(id: "volume:" + name, title: "Docker volume " + name,
                        subtitle: (path as NSString).lastPathComponent,
                        sizeBytes: FileStats.info(path)?.size ?? 0)
        }
        return BackupSet(folder: folder, date: f.date(from: (folder as NSString).lastPathComponent),
                         files: files, dockerImages: images, dockerVolumes: volumes, richEntries: rich)
    }

    // MARK: Verify

    /// Verifies stored SHA-256 digests on disk without modifying anything.
    public func verify(_ set: BackupSet) -> VerifyReport {
        var r = VerifyReport()
        let filesRoot = set.folder + "/files"
        for entry in set.richEntries {
            if isCancelled() { r.failures.append("Verification cancelled."); break }
            if entry.id.hasPrefix("image:") {
                let path = String(entry.id.dropFirst("image:".count))
                verifySingleFile(path: path, label: entry.title, expected: entry.sha256, into: &r)
            } else if entry.id.hasPrefix("volume:") {
                let path = set.folder + "/docker-volumes/" + entry.subtitle
                verifySingleFile(path: path, label: entry.title, expected: entry.sha256, into: &r)
            } else {
                if let archiveFile = entry.archiveFile {
                    let archivePath = set.folder + "/archives/" + archiveFile
                    verifySingleFile(path: archivePath, label: entry.title, expected: entry.sha256, into: &r)
                } else {
                    let src = filesRoot + entry.id
                    guard FileStats.exists(src) else { r.failures.append("\(entry.title): missing from backup."); continue }
                    if let expected = entry.sha256 {
                        verifySingleFile(path: src, label: entry.title, expected: expected, into: &r)
                    } else if let map = entry.fileHashes {
                        var ok = true
                        for (rel, expected) in map.sorted(by: { $0.key < $1.key }) {
                            if isCancelled() { r.failures.append("Verification cancelled."); return r }
                            let p = rel.isEmpty ? src : src + "/" + rel
                            guard let actual = SHA256Hasher.hashFile(p, nocache: true) else {
                                r.failures.append("\(entry.title): missing \(rel)."); ok = false; continue
                            }
                            if actual != expected {
                                r.failures.append("\(entry.title): \(rel) checksum mismatch."); ok = false
                            }
                        }
                        if ok { r.verified += 1 }
                    } else {
                        r.unhashed += 1
                    }
                }
            }
        }
        return r
    }

    private func verifySingleFile(path: String, label: String, expected: String?, into r: inout VerifyReport) {
        guard FileStats.exists(path) else { r.failures.append("\(label): missing from backup."); return }
        guard let expected else { r.unhashed += 1; return }
        guard let actual = SHA256Hasher.hashFile(path, nocache: true) else {
            r.failures.append("\(label): could not read file."); return
        }
        if actual == expected { r.verified += 1 } else { r.failures.append("\(label): checksum mismatch.") }
    }

    // MARK: Restore

    private func advance(_ bytes: Int) throws {
        if isCancelled() { throw Cleaner.Cancelled() }
        handled += Int64(bytes)
        progress(handled, toHandle)
    }

    private static func isAtOrInside(_ path: String, _ dir: String) -> Bool {
        path == dir || path.hasPrefix(dir + "/")
    }

    public func restore(_ set: BackupSet) throws -> RestoreReport {
        var r = RestoreReport()
        let fm = FileManager.default
        let filesRoot = set.folder + "/files"

        // Only paths inside the home folder are ever written, whatever the manifest says.
        let valid = set.files.filter { p in
            let clean = (p as NSString).standardizingPath
            return clean == p && p.hasPrefix(home + "/")
        }
        // A link inside the home folder could still lead a restore outside it.
        func real(_ path: String) -> String {
            var p = path
            while p != "/" && !FileStats.exists(p) { p = (p as NSString).deletingLastPathComponent }
            return URL(fileURLWithPath: p).resolvingSymlinksInPath().path
        }
        let realHome = real(home)
        let desktopDirs = [home + "/Library/Application Support/Claude", home + "/Library/Logs/Claude"]
        let codeDir = home + "/.claude"
        let xcodeDir = home + "/Library/Developer/Xcode"
        let cacheDirs = developer.packageCaches.map(\.path)

        /// Why an app that is running makes a path unsafe to write.
        func inUse(_ p: String) -> String? {
            if desktopDirs.contains(where: { Self.isAtOrInside(p, $0) }) && claudeDesktopRunning() {
                return "Claude Desktop is running"
            }
            if Self.isAtOrInside(p, codeDir) && claudeCodeRunning() {
                return "Claude Code is running"
            }
            if Self.isAtOrInside(p, xcodeDir) && xcodeRunning() {
                return "Xcode or xcodebuild is running"
            }
            if cacheDirs.contains(where: { Self.isAtOrInside(p, $0) }) && installRunning() {
                return "a package install or CI job is running"
            }
            return nil
        }

        for p in set.files where !valid.contains(p) {
            r.failures.append("\(p): refused, it is outside your home folder.")
        }

        let archiveByPath = Dictionary(set.richEntries.compactMap { e in e.archiveFile.map { (e.id, $0) } },
                                       uniquingKeysWith: { a, _ in a })
        var need: Int64 = 0
        for p in valid {
            if let archiveName = archiveByPath[p] {
                need += FileStats.info(set.folder + "/archives/" + archiveName)?.size ?? 0
            } else {
                need += FileStats.usage(of: filesRoot + p).apparentBytes
            }
        }
        let free = FileStats.freeSpace(at: home)
        if need > free - free / 20 { throw RestoreError.notEnoughSpace(need: need, free: free) }

        handled = 0
        toHandle = 2 * need

        for p in valid {
            if isCancelled() { r.failures.append("\(p): cancelled."); continue }
            if let why = inUse(p) { r.failures.append("\(p): \(why), so it was not restored."); continue }
            let parentPath = (p as NSString).deletingLastPathComponent
            let parent = real(parentPath)
            guard parent == realHome || parent.hasPrefix(realHome + "/") else {
                r.failures.append("\(p): refused, a link leads it outside your home folder."); continue
            }
            guard !FileStats.exists(p) else {
                r.skipped.append("\(p): something is already there, so it was not overwritten."); continue
            }
            if let archiveName = archiveByPath[p] {
                let archivePath = set.folder + "/archives/" + archiveName
                guard FileStats.exists(archivePath) else { r.failures.append("\(p): archive missing from backup."); continue }
                guard let tar = shell.find("tar") else { r.failures.append("\(p): tar not found."); continue }
                do {
                    log("Restoring archive \(p)…")
                    try fm.createDirectory(atPath: parentPath, withIntermediateDirectories: true)
                    let res = shell.run(tar, ["-xf", archivePath, "-C", parentPath], timeout: Shell.longTimeout)
                    guard res.ok, FileStats.exists(p) else {
                        try? fm.removeItem(atPath: p)
                        r.failures.append("\(p): could not extract archive (\(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))."); continue
                    }
                    r.restored.append(p); r.bytesRestored += FileStats.usage(of: p).allocatedBytes
                } catch {
                    try? fm.removeItem(atPath: p)
                    r.failures.append("\(p): \(error). The partial copy was removed; the backup is untouched.")
                }
                continue
            }
            let src = filesRoot + p
            guard FileStats.exists(src) else { r.failures.append("\(p): not found in the backup."); continue }
            do {
                log("Restoring \(p)…")
                try Cleaner.copyTree(from: src, to: p) { try self.advance($0) }
                Cleaner.flushToDisk(p)
                try Cleaner.compareTrees(src, p) { try self.advance($0) }
                r.restored.append(p); r.bytesRestored += FileStats.usage(of: p).allocatedBytes
            } catch {
                // We created this copy, so removing it leaves things as they were.
                try? fm.removeItem(atPath: p)
                r.failures.append("\(p): \(error). The partial copy was removed; the backup is untouched.")
            }
        }

        var cachedTarImage: (image: String, isLocal: Bool)?
        for (title, file) in set.dockerImages {
            if isCancelled() { r.failures.append("Image \(title): cancelled."); continue }
            restoreImage(title, file, into: &r)
        }
        for (name, file) in set.dockerVolumes {
            if isCancelled() { r.failures.append("Volume \(name): cancelled."); continue }
            if let docker, cachedTarImage == nil { cachedTarImage = DockerScanner.resolveTarImage(docker) }
            restoreVolume(name, file, tarInfo: cachedTarImage, into: &r)
        }
        return r
    }

    func restoreImage(_ title: String, _ file: String, into r: inout RestoreReport) {
        guard let docker else { r.failures.append("Image \(title): Docker not found."); return }
        guard FileStats.exists(file) else { r.failures.append("Image \(title): file not found in the backup."); return }
        log("Loading image \(title)…")
        let res = Shell.run(docker, ["load", "-i", file], timeout: Shell.longTimeout)
        if res.ok { r.restored.append("Docker image \(title)") }
        else { r.failures.append("Image \(title): \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
    }

    func restoreVolume(_ name: String, _ file: String, tarInfo: (image: String, isLocal: Bool)? = nil, into r: inout RestoreReport) {
        guard let docker else { r.failures.append("Volume \(name): Docker not found."); return }
        guard let input = FileHandle(forReadingAtPath: file) else {
            r.failures.append("Volume \(name): file not found in the backup."); return
        }
        defer { try? input.close() }
        let existing = Shell.run(docker, ["volume", "inspect", name])
        // "volume create" succeeds on an existing volume, so no answer must not be read as "no such volume".
        if existing.timedOut { r.failures.append("Volume \(name): Docker did not answer, so nothing was touched."); return }
        if existing.ok {
            r.skipped.append("Docker volume \(name): a volume with that name already exists, so it was not touched."); return
        }
        guard Shell.run(docker, ["volume", "create", name]).ok else {
            r.failures.append("Volume \(name): could not create it. Is Docker running?"); return
        }
        let chosen = tarInfo ?? DockerScanner.resolveTarImage(docker)
        log("Restoring volume \(name)…")
        var args = ["run", "--rm", "-i", "--network", "none", "--user", "0", "--entrypoint", "tar"]
        if chosen.isLocal { args += ["--pull", "never"] }
        args += ["-v", "\(name):/data", chosen.image, "xzf", "-", "-C", "/data"]
        let res = Shell.run(docker, args, stdinFrom: input, timeout: Shell.longTimeout)
        if res.ok { r.restored.append("Docker volume \(name)") }
        else {
            // We created this volume a moment ago, so removing it leaves things as they were.
            Shell.run(docker, ["volume", "rm", name])
            r.failures.append("Volume \(name): \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)). The partial volume was removed.")
        }
    }
}
