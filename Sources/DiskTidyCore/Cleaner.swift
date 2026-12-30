import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct ActionReport: Sendable {
    public var completed: [String] = []            // item ids
    public var failures: [(id: String, message: String)] = []
    public var bytesRemoved: Int64 = 0
    public var backupFolder: String?
    public var colimaTrimmed = false
    public var colimaTrimmedBytes: Int64 = 0
    public init() {}
}

public enum CleanerError: Error, CustomStringConvertible {
    case sameDisk, notWritable(String), notEnoughSpace(need: Int64, free: Int64)
    public var description: String {
        switch self {
        case .sameDisk: return "The backup location is on your Mac's own disk. Choose an external drive."
        case .notWritable(let p): return "Cannot write to \(p). If macOS asked for permission, allow access and try again."
        case .notEnoughSpace(let n, let f): return "The backup needs \(Format.bytes(n)) but the drive has \(Format.bytes(f)) free."
        }
    }
}

/// Deletes items, or copies them to a backup drive, checks every byte, and only then removes them.
public final class Cleaner {
    public let home: String
    public let docker: String?
    public let colima: String?
    public let shell: any ShellRunning
    /// Tests run on one disk, so they switch the same-disk guard off.
    public var allowSameDisk = false
    /// Tests can force the ExFAT symlink archive fallback on any filesystem.
    public var forceTarForSymlinks = false
    public var log: (String) -> Void = { _ in }
    /// Bytes handled and bytes to handle while moving files. Copying and checking each count once.
    public var progress: (Int64, Int64) -> Void = { _, _ in }
    public var isCancelled: () -> Bool = { false }
    private var handled: Int64 = 0, toHandle: Int64 = 0

    let guardScanner: ClaudeScanner
    let developer: DeveloperScanner
    public var xcodeRunning: () -> Bool = { Shell.isRunning(processNamed: "Xcode") || Shell.isRunning(processNamed: "xcodebuild") }
    public var installRunning: () -> Bool = { Shell.isInstallRunning() }
    public var dockerBuildRunning: () -> Bool = { Shell.isDockerBuildRunning() }
    public var claudeDesktopRunning: () -> Bool = { Shell.isRunning(processNamed: "Claude") }
    public var claudeCodeRunning: () -> Bool = { Shell.isClaudeCodeRunning() }
    public var editorRunning: (String) -> Bool = { DeveloperScanner.isEditorRunning($0) }

    static let developerCategories: Set<ItemCategory> = [.simulatorCache, .simulator, .simulatorRuntime, .xcodeData, .packageCache, .editorCache, .aiCache, .colimaDisk]

    /// Why a file item must be left alone, or nil. Developer items use an allow-list, the rest the protection rules.
    func refusal(_ item: CleanupItem) -> String? {
        if let why = runningRefusal(item) { return why }
        if Self.developerCategories.contains(item.category) {
            return developer.refusal(for: item, xcodeRunning: item.category == .xcodeData && xcodeRunning(),
                                     installRunning: item.category == .packageCache && installRunning(),
                                     editorRunning: editorRunning)
        }
        return item.paths.lazy.compactMap(guardScanner.protectedPath(within:)).first.map { "Refused: \($0) is protected." }
    }

    /// Asked again for each item just before it is touched, because the app may have opened during the re-scan.
    func runningRefusal(_ item: CleanupItem) -> String? {
        let desktop = [guardScanner.appDir, guardScanner.logDir]
        if item.paths.contains(where: { p in desktop.contains { p == $0 || p.hasPrefix($0 + "/") } }) && claudeDesktopRunning() {
            return "\(item.title): Claude Desktop is running, so it was left alone."
        }
        if [.codeTranscripts, .codeDebug].contains(item.category) && claudeCodeRunning() {
            return "\(item.title): Claude Code is running, so it was left alone."
        }
        return nil
    }

    public init(home: String = NSHomeDirectory(), docker: String? = Shell.find("docker"),
                colima: String? = Shell.find("colima"), shell: any ShellRunning = SystemShell()) {
        self.home = home; self.docker = docker; self.colima = colima; self.shell = shell
        self.guardScanner = ClaudeScanner(home: home)
        self.developer = DeveloperScanner(home: home)
    }

    // MARK: Delete

    public func delete(_ items: [CleanupItem]) -> ActionReport {
        var r = ActionReport()
        var touchedDocker = false
        for item in items {
            if isCancelled() { r.failures.append((item.id, "\(item.title): cancelled.")); continue }
            guard item.safety.allowsDelete else {
                r.failures.append((item.id, "\(item.title) can only be moved to a backup.")); continue
            }
            switch item.kind {
            case .files:
                if let why = refusal(item) { r.failures.append((item.id, why)); continue }
                var ok = true
                for p in item.paths where FileStats.exists(p) {
                    do { try FileManager.default.removeItem(atPath: p) }
                    catch { ok = false; r.failures.append((item.id, "Could not delete \(p): \(error.localizedDescription)")) }
                }
                if ok { r.completed.append(item.id); r.bytesRemoved += item.sizeBytes; log("Deleted \(item.title)") }
            case .dockerImage(let id, let refs):
                touchedDocker = true
                dockerStep(item, ["image", "rm"] + (refs.isEmpty ? [id] : refs), into: &r)
            case .dockerVolume(let name):
                touchedDocker = true
                dockerStep(item, ["volume", "rm", name], into: &r)
            case .dockerBuildCache:
                if dockerBuildRunning() {
                    r.failures.append((item.id, "\(item.title): a Docker build is running, so it was left alone.")); continue
                }
                touchedDocker = true
                dockerStep(item, ["builder", "prune", "--all", "--force"], into: &r)
            case .dockerContainer(let id, _):
                touchedDocker = true
                dockerStep(item, ["container", "rm", id], into: &r)
            case .simulator(let udid):
                if let why = refusal(item) { r.failures.append((item.id, why)); continue }
                let res = shell.run("/usr/bin/xcrun", ["simctl", "erase", udid], timeout: Shell.longTimeout)
                if res.ok { r.completed.append(item.id); r.bytesRemoved += item.sizeBytes; log("Erased \(item.title)") }
                else { r.failures.append((item.id, res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))) }
            case .simulatorRuntime(let id):
                if let why = refusal(item) { r.failures.append((item.id, why)); continue }
                let res = shell.run("/usr/bin/xcrun", ["simctl", "runtime", "delete", id], timeout: Shell.longTimeout)
                if res.ok { r.completed.append(item.id); r.bytesRemoved += item.sizeBytes; log("Deleted runtime \(item.title)") }
                else { r.failures.append((item.id, res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))) }
            case .unavailableSimulators:
                if let why = refusal(item) { r.failures.append((item.id, why)); continue }
                let res = shell.run("/usr/bin/xcrun", ["simctl", "delete", "unavailable"], timeout: Shell.longTimeout)
                if res.ok { r.completed.append(item.id); r.bytesRemoved += item.sizeBytes; log("Deleted \(item.title)") }
                else { r.failures.append((item.id, res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))) }
            }
        }
        if touchedDocker {
            let trimmed = trimColimaDetailed()
            r.colimaTrimmed = trimmed.ok
            r.colimaTrimmedBytes = trimmed.bytes
        }
        return r
    }

    func dockerStep(_ item: CleanupItem, _ args: [String], into r: inout ActionReport) {
        guard let docker else { r.failures.append((item.id, "Docker not found.")); return }
        let res = shell.run(docker, args, timeout: Shell.longTimeout)
        if res.ok { r.completed.append(item.id); r.bytesRemoved += item.sizeBytes; log("Removed \(item.title)") }
        else { r.failures.append((item.id, res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))) }
    }

    /// Hands space freed inside Colima back to macOS across all running profiles.
    @discardableResult
    public func trimColima() -> Bool {
        trimColimaDetailed().ok
    }

    /// Trims all running Colima profiles and reports total trimmed bytes from `fstrim -av`.
    public func trimColimaDetailed() -> (ok: Bool, bytes: Int64) {
        guard let colima else { return (false, 0) }
        log("Trimming Colima's disk so macOS gets the space back…")
        let running = Self.runningProfiles(Shell.run(colima, ["list", "--json"]).stdout)
        let profiles = running.isEmpty ? ["default"] : running
        var allOK = true
        var totalTrimmed: Int64 = 0
        for profile in profiles {
            let res = Shell.run(colima, ["ssh", "--profile", profile, "--", "sudo", "fstrim", "-av"], timeout: Shell.longTimeout)
            if res.ok {
                totalTrimmed += Self.parseFstrimBytes(res.stdout)
            } else {
                allOK = false
            }
        }
        return (allOK, totalTrimmed)
    }

    /// Parses lines like `/: 59.8 GiB (64209731584 bytes) trimmed on /dev/vda1`.
    public static func parseFstrimBytes(_ output: String) -> Int64 {
        var total: Int64 = 0
        for line in output.split(separator: "\n") {
            guard let open = line.range(of: "("),
                  let bytesRange = line.range(of: " bytes)", range: open.upperBound..<line.endIndex),
                  let value = Int64(line[open.upperBound..<bytesRange.lowerBound].trimmingCharacters(in: .whitespaces)) else {
                continue
            }
            total += value
        }
        return total
    }

    /// `colima list --json` prints one object per line.
    static func runningProfiles(_ json: String) -> [String] {
        json.split(separator: "\n").compactMap { line in
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  o["status"] as? String == "Running" else { return nil }
            return o["name"] as? String
        }
    }

    // MARK: Move to backup

    public func moveToBackup(_ items: [CleanupItem], destination: String) throws -> ActionReport {
        if !allowSameDisk, let a = FileStats.deviceID(of: destination), let b = FileStats.deviceID(of: home), a == b {
            throw CleanerError.sameDisk
        }
        let now = Date()
        let stamp: String = {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "yyyyMMdd_HHmmss"
            return f.string(from: now)
        }()
        let run = destination + "/DiskTidyBackup/" + stamp

        // Measure apparent bytes once for file items and reuse for both space check and progress.
        var fileBytesByID: [String: Int64] = [:]
        var need: Int64 = 0
        var totalFileBytes: Int64 = 0
        for item in items {
            if item.kind == .files {
                let b = FileStats.usage(of: item.paths).apparentBytes
                fileBytesByID[item.id] = b
                need += b
                totalFileBytes += b
            } else {
                need += item.backupSizeBytes ?? item.sizeBytes
            }
        }
        let free = FileStats.freeSpace(at: destination)
        if need > free - free / 20 { throw CleanerError.notEnoughSpace(need: need, free: free) }
        do { try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true) }
        catch { throw CleanerError.notWritable(destination) }

        var r = ActionReport(); r.backupFolder = run
        var manifestText = "Disk Tidy backup \(Format.date(now))\n\n"
        var structured = BackupManifest(date: now)
        var touchedDocker = false
        var cachedTarImage: (image: String, isLocal: Bool)?
        handled = 0
        toHandle = 2 * totalFileBytes

        // Written before each removal: a backup missing from the manifest could not be restored by the app.
        func record(_ lines: String, mutate: (inout BackupManifest) -> Void) throws {
            var next = structured
            mutate(&next)
            try (manifestText + lines).write(toFile: run + "/MANIFEST.txt", atomically: true, encoding: .utf8)
            try next.write(to: run)
            manifestText += lines
            structured = next
        }
        try? Self.restoreText(run).write(toFile: run + "/RESTORE.txt", atomically: true, encoding: .utf8)

        for item in items {
            if isCancelled() { r.failures.append((item.id, "\(item.title): cancelled. Original left in place.")); continue }
            switch item.kind {
            case .files:
                if item.category == .colimaDisk {
                    r.failures.append((item.id, "\(item.title): a Colima disk cannot be backed up here, only deleted.")); continue
                }
                // sessiondata.img is protected from deletion but is meant to be moved. Nothing else skips the rules.
                let isSessionData = item.paths == [guardScanner.bundleDir + "/sessiondata.img"]
                if let why = isSessionData ? runningRefusal(item) : refusal(item) { r.failures.append((item.id, why)); continue }
                let files = run + "/files"
                let archives = run + "/archives"
                let exfatDestination = forceTarForSymlinks || Self.isExFATOrFAT(destination)
                var copied: [String] = []
                var createdArchives: [String] = []
                var manifestEntries: [BackupManifest.FileEntry] = []
                var manifestLines: [String] = []
                do {
                    log("Copying \(item.title)…")
                    let existing = item.paths.filter(FileStats.exists)
                    guard !existing.isEmpty else {
                        r.failures.append((item.id, "\(item.title): no longer present on disk, so nothing was moved.")); continue
                    }
                    for (idx, p) in existing.enumerated() {
                        // MANIFEST.txt is one path per line, so a path with a line break could not be read back.
                        guard !p.contains(where: \.isNewline) else { throw Unlistable(path: p) }
                        copied.append(p)
                        let label = existing.count == 1 ? item.title : "\(item.title) (\((p as NSString).lastPathComponent))"
                        if exfatDestination && Self.containsSymlink(p) {
                            let archiveName = "\(Self.safeName(label))_\(idx).tar"
                            let archivePath = archives + "/" + archiveName
                            createdArchives.append(archivePath)
                            log("Archiving \(label) to preserve symbolic links on this drive…")
                            try Self.archiveTree(p, to: archivePath, shell: shell)
                            Self.flushToDisk(archivePath)
                            guard let tar = shell.find("tar"), shell.run(tar, ["-tf", archivePath], timeout: Shell.longTimeout).ok else {
                                throw Mismatch(path: p)
                            }
                            let digest = SHA256Hasher.hashFile(archivePath, nocache: true)
                            let u = FileStats.usage(of: p)
                            try advance(Int(min(Int64(Int.max), 2 * u.apparentBytes)))
                            manifestEntries.append(BackupManifest.FileEntry(
                                path: p, title: label, sizeBytes: u.apparentBytes, sha256: digest, archiveFile: archiveName))
                            manifestLines.append("archive \(p) -> \(archivePath)\n")
                        } else {
                            try copyPreservingPath(p, into: files)
                            Self.flushToDisk(files + p)
                            log("Checking \(item.title) byte for byte…")
                            let hashes = try Self.compareTreesCollectingHashes(p, files + p) { try self.advance($0) }
                            let u = FileStats.usage(of: p)
                            let singleHash = FileStats.info(p)?.isFile == true ? hashes[""] : nil
                            let dirHashes = FileStats.info(p)?.isDir == true ? hashes : nil
                            manifestEntries.append(BackupManifest.FileEntry(
                                path: p, title: label, sizeBytes: u.apparentBytes, sha256: singleHash, fileHashes: dirHashes))
                            manifestLines.append("\(p)\n")
                        }
                    }
                    try record(manifestLines.joined()) { $0.files.append(contentsOf: manifestEntries) }
                } catch {
                    // An unfinished copy is no use to anyone. These are only ever paths this run created.
                    for p in copied { try? FileManager.default.removeItem(atPath: files + p) }
                    for a in createdArchives { try? FileManager.default.removeItem(atPath: a) }
                    r.failures.append((item.id, "\(item.title): \(error). Original left in place.")); continue
                }
                // Only what was copied and checked is removed.
                var removed = 0
                do {
                    for p in copied { try FileManager.default.removeItem(atPath: p); removed += 1 }
                    r.completed.append(item.id); r.bytesRemoved += item.sizeBytes
                    log("Moved \(item.title)")
                } catch {
                    r.failures.append((item.id, "\(item.title): backed up and checked, but only \(removed) of \(copied.count) parts were removed from your Mac (\(error.localizedDescription))."))
                }
            case .dockerImage(let id, let refs):
                touchedDocker = true
                let shortID = Self.shortDockerID(id)
                let fileName = Self.safeName(item.title) + "_" + shortID + ".tar"
                let file = run + "/docker-images/" + fileName
                let names = refs.isEmpty ? [id] : refs
                if exportDockerImage(names, to: file, item: item, report: &r) {
                    let actualSize = FileStats.info(file)?.size ?? (item.backupSizeBytes ?? item.sizeBytes)
                    let digest = SHA256Hasher.hashFile(file, nocache: true)
                    do {
                        try record("docker image \(item.title) -> \(file)\n") {
                            $0.dockerImages.append(BackupManifest.DockerImageEntry(
                                title: item.title, imageID: id, file: fileName, sizeBytes: actualSize, sha256: digest))
                        }
                        dockerStep(item, ["image", "rm"] + names, into: &r)
                    } catch {
                        r.failures.append((item.id, "\(item.title): the backup list could not be written, so the image was left in place."))
                    }
                }
            case .dockerVolume(let name):
                touchedDocker = true
                let fileName = name + ".tgz"
                let file = run + "/docker-volumes/" + fileName
                if let docker, cachedTarImage == nil { cachedTarImage = DockerScanner.resolveTarImage(docker) }
                if exportDockerVolume(name, to: file, tarInfo: cachedTarImage, item: item, report: &r) {
                    let actualSize = FileStats.info(file)?.size ?? item.sizeBytes
                    let digest = SHA256Hasher.hashFile(file, nocache: true)
                    do {
                        try record("docker volume \(name) -> \(file)\n") {
                            $0.dockerVolumes.append(BackupManifest.DockerVolumeEntry(
                                name: name, file: fileName, sizeBytes: actualSize, sha256: digest))
                        }
                        dockerStep(item, ["volume", "rm", name], into: &r)
                    } catch {
                        r.failures.append((item.id, "\(item.title): the backup list could not be written, so the volume was left in place."))
                    }
                }
            case .simulator:
                r.failures.append((item.id, "\(item.title): a simulator cannot be backed up here, only erased."))
            case .simulatorRuntime:
                r.failures.append((item.id, "\(item.title): a simulator runtime cannot be backed up here, only deleted."))
            case .unavailableSimulators:
                r.failures.append((item.id, "\(item.title): unavailable simulators cannot be backed up here, only deleted."))
            case .dockerContainer:
                r.failures.append((item.id, "\(item.title): stopped containers cannot be backed up here, only removed."))
            case .dockerBuildCache:
                r.failures.append((item.id, "\(item.title): build cache cannot be backed up, only deleted."))
            }
        }
        if touchedDocker {
            let trimmed = trimColimaDetailed()
            r.colimaTrimmed = trimmed.ok
            r.colimaTrimmedBytes = trimmed.bytes
        }
        return r
    }

    static func shortDockerID(_ id: String) -> String {
        let stripped = id.hasPrefix("sha256:") ? String(id.dropFirst("sha256:".count)) : id
        return Self.safeName(String(stripped.prefix(12)))
    }

    public struct Cancelled: Error, CustomStringConvertible { public var description: String { "cancelled" } }
    struct Unlistable: Error, CustomStringConvertible {
        let path: String
        var description: String { "\(path) has a line break in its name, which the backup list cannot hold" }
    }

    private func advance(_ bytes: Int) throws {
        if isCancelled() { throw Cancelled() }
        handled += Int64(bytes)
        progress(handled, toHandle)
    }

    func copyPreservingPath(_ src: String, into root: String) throws {
        let dst = root + src
        try Self.copyTree(from: src, to: dst) { try self.advance($0) }
    }

    /// True when `path` is a symbolic link or a directory containing at least one symbolic link.
    public static func containsSymlink(_ path: String) -> Bool {
        guard let top = FileStats.info(path) else { return false }
        if top.isLink { return true }
        guard top.isDir, let walker = FileManager.default.enumerator(atPath: path) else { return false }
        while let rel = FileStats.pooled({ walker.nextObject() as? String }) {
            if FileStats.info(path + "/" + rel)?.isLink == true { return true }
        }
        return false
    }

    /// True when `path` resides on an ExFAT or FAT filesystem, which cannot store POSIX symbolic links.
    public static func isExFATOrFAT(_ path: String) -> Bool {
        #if canImport(Darwin)
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        let name = withUnsafePointer(to: &fs.f_fstypename) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
        }.lowercased()
        return name.contains("exfat") || name.contains("msdos") || name.contains("fat")
        #else
        return false
        #endif
    }

    static func archiveTree(_ src: String, to archivePath: String, shell: any ShellRunning) throws {
        guard let tar = shell.find("tar") else { throw Mismatch(path: src) }
        try FileManager.default.createDirectory(atPath: (archivePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let parent = (src as NSString).deletingLastPathComponent
        let base = (src as NSString).lastPathComponent
        let res = shell.run(tar, ["-cf", archivePath, "-C", parent, base], timeout: Shell.longTimeout)
        if !res.ok {
            try? FileManager.default.removeItem(atPath: archivePath)
            throw Mismatch(path: src)
        }
    }

    /// Copies a file, symbolic link, or directory tree in 4 MB chunks.
    /// Checking cancellation and reporting progress per chunk keeps large transfers responsive,
    /// and writing plain file bytes avoids macOS extended-attribute failures on ExFAT drives.
    public static func copyTree(from src: String, to dst: String, tick: (Int) throws -> Void = { _ in }) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if FileStats.exists(dst) { try fm.removeItem(atPath: dst) }
        guard let top = FileStats.info(src) else { throw Mismatch(path: src) }
        if top.isFile {
            try copySingleFile(from: src, to: dst, mtime: top.mtime, tick: tick)
            return
        }
        if top.isLink {
            let target = try fm.destinationOfSymbolicLink(atPath: src)
            try fm.createSymbolicLink(atPath: dst, withDestinationPath: target)
            return
        }
        try fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
        guard let walker = fm.enumerator(atPath: src) else { return }
        while let rel = FileStats.pooled({ walker.nextObject() as? String }) {
            let a = src + "/" + rel, b = dst + "/" + rel
            guard let info = FileStats.info(a) else { continue }
            if info.isDir {
                try fm.createDirectory(atPath: b, withIntermediateDirectories: true)
            } else if info.isLink {
                let target = try fm.destinationOfSymbolicLink(atPath: a)
                try fm.createSymbolicLink(atPath: b, withDestinationPath: target)
            } else if info.isFile {
                try copySingleFile(from: a, to: b, mtime: info.mtime, tick: tick)
            }
        }
    }

    private static func copySingleFile(from src: String, to dst: String, mtime: Date, tick: (Int) throws -> Void) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard let reader = FileHandle(forReadingAtPath: src) else { throw Mismatch(path: src) }
        defer { try? reader.close() }
        guard fm.createFile(atPath: dst, contents: nil), let writer = FileHandle(forWritingAtPath: dst) else {
            throw CleanerError.notWritable((dst as NSString).deletingLastPathComponent)
        }
        defer { try? writer.close() }
        let chunk = 4 * 1024 * 1024
        var more = true
        while more {
            try FileStats.pooled {
                let data = reader.readData(ofLength: chunk)
                if data.isEmpty { more = false; return }
                try writer.write(contentsOf: data)
                try tick(data.count)
            }
        }
        // Best-effort modification date preservation (never fail on filesystems with coarse timestamps).
        try? fm.setAttributes([.modificationDate: mtime], ofItemAtPath: dst)
    }

    struct Mismatch: Error, CustomStringConvertible {
        let path: String
        var description: String { "copy of \(path) does not match the original" }
    }

    /// Compares every regular file under `src` with its copy under `dst`.
    public static func compareTrees(_ src: String, _ dst: String, tick: (Int) throws -> Void = { _ in }) throws {
        _ = try compareTreesCollectingHashes(src, dst, tick: tick)
    }

    /// Compares every regular file under `src` with `dst` byte for byte using `F_NOCACHE` on `dst`,
    /// returning SHA-256 hex digests keyed by relative path (`""` for a single file).
    static func compareTreesCollectingHashes(_ src: String, _ dst: String, tick: (Int) throws -> Void = { _ in }) throws -> [String: String] {
        guard let s = FileStats.info(src) else { return [:] }
        if s.isFile {
            let digest = try compareFilesDigest(src, dst, tick: tick)
            return ["": digest]
        }
        if s.isLink { try compareLinks(src, dst); return [:] }
        guard FileStats.isDirectory(dst) else { throw Mismatch(path: src) }
        guard let walker = FileManager.default.enumerator(atPath: src) else { return [:] }
        var hashes: [String: String] = [:]
        while let rel = FileStats.pooled({ walker.nextObject() as? String }) {
            let a = src + "/" + rel, b = dst + "/" + rel
            guard let i = FileStats.info(a) else { continue }
            if i.isFile { hashes[rel] = try compareFilesDigest(a, b, tick: tick) }
            else if i.isLink { try compareLinks(a, b) }
            else if !FileStats.isDirectory(b) { throw Mismatch(path: a) }
        }
        return hashes
    }

    static func compareLinks(_ a: String, _ b: String) throws {
        let fm = FileManager.default
        guard let ta = try? fm.destinationOfSymbolicLink(atPath: a),
              ta == (try? fm.destinationOfSymbolicLink(atPath: b)) else { throw Mismatch(path: a) }
    }

    /// Forces copied files onto the drive itself, so the check below reads what was really written.
    static func flushToDisk(_ path: String) {
        func flush(_ p: String) {
            let fd = open(p, O_RDONLY)
            guard fd >= 0 else { return }
            #if canImport(Darwin)
            if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) }
            #else
            fsync(fd)
            #endif
            close(fd)
        }
        guard let top = FileStats.info(path) else { return }
        if top.isFile { flush(path); return }
        guard top.isDir, let walker = FileManager.default.enumerator(atPath: path) else { return }
        while let rel = FileStats.pooled({ walker.nextObject() as? String }) {
            if FileStats.info(path + "/" + rel)?.isFile == true { flush(path + "/" + rel) }
        }
    }

    public static func compareFiles(_ a: String, _ b: String, tick: (Int) throws -> Void = { _ in }) throws {
        _ = try compareFilesDigest(a, b, tick: tick)
    }

    static func compareFilesDigest(_ a: String, _ b: String, tick: (Int) throws -> Void = { _ in }) throws -> String {
        guard let ha = FileHandle(forReadingAtPath: a), let hb = FileHandle(forReadingAtPath: b) else {
            throw Mismatch(path: a)
        }
        defer { try? ha.close(); try? hb.close() }
        #if canImport(Darwin)
        // Read the copy from the drive, not from memory.
        _ = fcntl(hb.fileDescriptor, F_NOCACHE, 1)
        #endif
        var hasher = SHA256Hasher()
        let chunk = 4 * 1024 * 1024
        // Each chunk is autoreleased: without a pool a large file would pile up in memory.
        var more = true
        while more {
            try FileStats.pooled {
                let da = ha.readData(ofLength: chunk), db = hb.readData(ofLength: chunk)
                if da != db { throw Mismatch(path: a) }
                if da.isEmpty { more = false; return }
                hasher.update(db)
                try tick(da.count)
            }
        }
        return hasher.finaliseHex()
    }

    // MARK: Docker export

    func exportDockerImage(_ names: [String], to file: String, item: CleanupItem, report r: inout ActionReport) -> Bool {
        guard let docker, let tar = Shell.find("tar") else { r.failures.append((item.id, "Docker or tar not found.")); return false }
        try? FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        log("Saving image \(item.title)…")
        let save = Shell.run(docker, ["save", "-o", file] + names, timeout: Shell.longTimeout)
        guard save.ok, Shell.run(tar, ["-tf", file], timeout: Shell.longTimeout).ok else {
            try? FileManager.default.removeItem(atPath: file)
            r.failures.append((item.id, "Could not save \(item.title): \(save.stderr). Image left in place."))
            return false
        }
        return true
    }

    func exportDockerVolume(_ name: String, to file: String, tarInfo: (image: String, isLocal: Bool)? = nil,
                            item: CleanupItem, report r: inout ActionReport) -> Bool {
        guard let docker, let tar = Shell.find("tar") else { r.failures.append((item.id, "Docker or tar not found.")); return false }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        _ = fm.createFile(atPath: file, contents: nil)
        guard let out = FileHandle(forWritingAtPath: file) else {
            r.failures.append((item.id, "Cannot write \(file).")); return false
        }
        let chosen = tarInfo ?? DockerScanner.resolveTarImage(docker)
        log("Exporting volume \(item.title)…")
        var args = ["run", "--rm", "--network", "none", "--user", "0", "--entrypoint", "tar"]
        if chosen.isLocal { args += ["--pull", "never"] }
        args += ["-v", "\(name):/data:ro", chosen.image, "czf", "-", "-C", "/data", "."]
        let res = Shell.run(docker, args, stdoutTo: out, timeout: Shell.longTimeout)
        try? out.close()
        guard res.ok, Shell.run(tar, ["-tzf", file], timeout: Shell.longTimeout).ok else {
            try? fm.removeItem(atPath: file)
            r.failures.append((item.id, "Could not export \(item.title): \(res.stderr). Volume left in place."))
            return false
        }
        return true
    }

    static func safeName(_ s: String) -> String {
        String(s.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
    }

    static func restoreText(_ run: String) -> String {
        """
        Disk Tidy backup
        ================
        files/            Every file, stored under its full original path.
        docker-images/    Saved Docker images.
        docker-volumes/   Docker volumes as compressed archives.
        manifest.json     Structured manifest with SHA-256 hashes.
        MANIFEST.txt      Plain-text list of what was moved.

        Easiest: open Disk Tidy, click Restore, choose this drive, and pick this backup.
        It checks every byte and never overwrites anything already in place.

        Or by hand. Restore files (quit Claude first):
          ditto "\(run)/files" /

        Restore one file or folder:
          ditto "\(run)/files/<original path>" "/<original path>"

        Restore a Docker image:
          docker load -i "\(run)/docker-images/<name>.tar"

        Restore a Docker volume:
          docker volume create <name>
          docker run --rm -i -v <name>:/data alpine tar xzf - -C /data < "\(run)/docker-volumes/<name>.tgz"

        Cowork session data (sessiondata.img): once Claude Desktop has re-downloaded
        its VM, quit Claude and copy it back with the ditto command above.
        """
    }
}
