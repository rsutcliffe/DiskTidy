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
    /// Tests run on one disk, so they switch the same-disk guard off.
    public var allowSameDisk = false
    public var log: (String) -> Void = { _ in }
    /// Bytes handled and bytes to handle while moving files. Copying and checking each count once.
    public var progress: (Int64, Int64) -> Void = { _, _ in }
    public var isCancelled: () -> Bool = { false }
    private var handled: Int64 = 0, toHandle: Int64 = 0

    let guardScanner: ClaudeScanner
    let developer: DeveloperScanner
    public var xcodeRunning: () -> Bool = { Shell.isRunning(processNamed: "Xcode") || Shell.isRunning(processNamed: "xcodebuild") }

    public var installRunning: () -> Bool = { Shell.isInstallRunning() }
    public var claudeDesktopRunning: () -> Bool = { Shell.isRunning(processNamed: "Claude") }
    public var claudeCodeRunning: () -> Bool = { Shell.isClaudeCodeRunning() }

    static let developerCategories: Set<ItemCategory> = [.simulatorCache, .simulator, .xcodeData, .packageCache, .colimaDisk]

    /// Why a file item must be left alone, or nil. Developer items use an allow-list, the rest the protection rules.
    func refusal(_ item: CleanupItem) -> String? {
        if let why = runningRefusal(item) { return why }
        if Self.developerCategories.contains(item.category) {
            return developer.refusal(for: item, xcodeRunning: item.category == .xcodeData && xcodeRunning(),
                                     installRunning: item.category == .packageCache && installRunning())
        }
        return item.paths.lazy.compactMap(guardScanner.protectedPath(within:)).first.map { "Refused: \($0) is protected." }
    }

    /// Asked again for each item just before it is touched, because the app may have opened during the re-scan.
    func runningRefusal(_ item: CleanupItem) -> String? {
        let desktop = [guardScanner.appDir, guardScanner.logDir]
        if item.paths.contains(where: { p in desktop.contains { p.hasPrefix($0) } }) && claudeDesktopRunning() {
            return "\(item.title): Claude Desktop is running, so it was left alone."
        }
        if [.codeTranscripts, .codeDebug].contains(item.category) && claudeCodeRunning() {
            return "\(item.title): Claude Code is running, so it was left alone."
        }
        return nil
    }

    public init(home: String = NSHomeDirectory(), docker: String? = Shell.find("docker"), colima: String? = Shell.find("colima")) {
        self.home = home; self.docker = docker; self.colima = colima
        self.guardScanner = ClaudeScanner(home: home)
        self.developer = DeveloperScanner(home: home)
    }

    // MARK: Delete

    public func delete(_ items: [CleanupItem]) -> ActionReport {
        var r = ActionReport()
        var touchedDocker = false
        for item in items {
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
                touchedDocker = true
                dockerStep(item, ["builder", "prune", "--all", "--force"], into: &r)
            case .simulator(let udid):
                if let why = refusal(item) { r.failures.append((item.id, why)); continue }
                let res = Shell.run("/usr/bin/xcrun", ["simctl", "erase", udid], timeout: Shell.longTimeout)
                if res.ok { r.completed.append(item.id); r.bytesRemoved += item.sizeBytes; log("Erased \(item.title)") }
                else { r.failures.append((item.id, res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))) }
            }
        }
        if touchedDocker { r.colimaTrimmed = trimColima() }
        return r
    }

    func dockerStep(_ item: CleanupItem, _ args: [String], into r: inout ActionReport) {
        guard let docker else { r.failures.append((item.id, "Docker not found.")); return }
        let res = Shell.run(docker, args, timeout: Shell.longTimeout)
        if res.ok { r.completed.append(item.id); r.bytesRemoved += item.sizeBytes; log("Removed \(item.title)") }
        else { r.failures.append((item.id, res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))) }
    }

    /// Hands space freed inside Colima back to macOS.
    @discardableResult
    public func trimColima() -> Bool {
        guard let colima else { return false }
        log("Trimming Colima's disk so macOS gets the space back…")
        let running = Self.runningProfiles(Shell.run(colima, ["list", "--json"]).stdout)
        return (running.isEmpty ? ["default"] : running).map { profile in
            Shell.run(colima, ["ssh", "--profile", profile, "--", "sudo", "fstrim", "-a"], timeout: Shell.longTimeout).ok
        }.allSatisfy { $0 }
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
        let stamp: String = {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "yyyyMMdd_HHmmss"
            return f.string(from: Date())
        }()
        let run = destination + "/DiskTidyBackup/" + stamp

        let need = items.reduce(Int64(0)) { sum, item in
            sum + (item.kind == .files ? FileStats.usage(of: item.paths).apparentBytes : item.sizeBytes)
        }
        let free = FileStats.freeSpace(at: destination)
        if need > free - free / 20 { throw CleanerError.notEnoughSpace(need: need, free: free) }
        do { try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true) }
        catch { throw CleanerError.notWritable(destination) }

        var r = ActionReport(); r.backupFolder = run
        var manifest = "Disk Tidy backup \(Format.date(Date()))\n\n"
        var touchedDocker = false
        handled = 0
        toHandle = 2 * items.reduce(Int64(0)) { $0 + ($1.kind == .files ? FileStats.usage(of: $1.paths).apparentBytes : 0) }
        // Written before each removal: a backup missing from the list could not be restored by the app.
        func record(_ lines: String) throws {
            try (manifest + lines).write(toFile: run + "/MANIFEST.txt", atomically: true, encoding: .utf8)
            manifest += lines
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
                var copied: [String] = []
                do {
                    log("Copying \(item.title)…")
                    for p in item.paths where FileStats.exists(p) {
                        // The list is one path per line, so a path with a line break could not be read back.
                        guard !p.contains(where: \.isNewline) else { throw Unlistable(path: p) }
                        copied.append(p)
                        try copyPreservingPath(p, into: files)
                    }
                    for p in copied { Self.flushToDisk(files + p) }
                    log("Checking \(item.title) byte for byte…")
                    for p in copied { try Self.compareTrees(p, files + p) { try self.advance($0) } }
                    try record(copied.map { "\($0)\n" }.joined())
                } catch {
                    // An unfinished copy is no use to anyone. These are only ever paths this run created.
                    for p in copied { try? FileManager.default.removeItem(atPath: files + p) }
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
                let file = run + "/docker-images/" + Self.safeName(item.title) + ".tar"
                let names = refs.isEmpty ? [id] : refs
                if exportDockerImage(names, to: file, item: item, report: &r) {
                    do {
                        try record("docker image \(item.title) -> \(file)\n")
                        dockerStep(item, ["image", "rm"] + names, into: &r)
                    } catch {
                        r.failures.append((item.id, "\(item.title): the backup list could not be written, so the image was left in place."))
                    }
                }
            case .dockerVolume(let name):
                touchedDocker = true
                let file = run + "/docker-volumes/" + name + ".tgz"
                if exportDockerVolume(name, to: file, item: item, report: &r) {
                    do {
                        try record("docker volume \(name) -> \(file)\n")
                        dockerStep(item, ["volume", "rm", name], into: &r)
                    } catch {
                        r.failures.append((item.id, "\(item.title): the backup list could not be written, so the volume was left in place."))
                    }
                }
            case .simulator:
                r.failures.append((item.id, "\(item.title): a simulator cannot be backed up here, only erased."))
            case .dockerBuildCache:
                r.failures.append((item.id, "\(item.title): build cache cannot be backed up, only deleted."))
            }
        }
        if touchedDocker { r.colimaTrimmed = trimColima() }
        return r
    }

    struct Cancelled: Error, CustomStringConvertible { var description: String { "cancelled" } }
    struct Unlistable: Error, CustomStringConvertible {
        let path: String
        var description: String { "\(path) has a line break in its name, which the backup list cannot hold" }
    }

    private func advance(_ bytes: Int) throws {
        if isCancelled() { throw Cancelled() }
        handled += Int64(bytes)
        progress(handled, toHandle)
    }

    /// Counts each file as it is copied, and skips the rest once cancelled.
    private final class CopyWatcher: NSObject, FileManagerDelegate {
        let file: (Int64) -> Bool
        init(_ file: @escaping (Int64) -> Bool) { self.file = file }
        func fileManager(_ fm: FileManager, shouldCopyItemAtPath src: String, toPath dst: String) -> Bool {
            file(FileStats.info(src).map { $0.isFile ? $0.size : 0 } ?? 0)
        }
    }

    func copyPreservingPath(_ src: String, into root: String) throws {
        let dst = root + src
        // shortcut: a cancel takes effect between files; copy one large file in chunks if that is too slow.
        let watcher = CopyWatcher { [unowned self] size in (try? advance(Int(size))) != nil }
        let fm = FileManager()
        fm.delegate = watcher
        try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: dst) { try fm.removeItem(atPath: dst) }
        try withExtendedLifetime(watcher) { try fm.copyItem(atPath: src, toPath: dst) }
        if isCancelled() { throw Cancelled() }
    }

    struct Mismatch: Error, CustomStringConvertible {
        let path: String
        var description: String { "copy of \(path) does not match the original" }
    }

    /// Compares every regular file under `src` with its copy under `dst`.
    public static func compareTrees(_ src: String, _ dst: String, tick: (Int) throws -> Void = { _ in }) throws {
        guard let s = FileStats.info(src) else { return }
        if s.isFile { try compareFiles(src, dst, tick: tick); return }
        if s.isLink { try compareLinks(src, dst); return }
        guard FileStats.isDirectory(dst) else { throw Mismatch(path: src) }
        guard let walker = FileManager.default.enumerator(atPath: src) else { return }
        while let rel = FileStats.pooled({ walker.nextObject() as? String }) {
            let a = src + "/" + rel, b = dst + "/" + rel
            guard let i = FileStats.info(a) else { continue }
            if i.isFile { try compareFiles(a, b, tick: tick) }
            else if i.isLink { try compareLinks(a, b) }
            else if !FileStats.isDirectory(b) { throw Mismatch(path: a) }
        }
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
        guard let ha = FileHandle(forReadingAtPath: a), let hb = FileHandle(forReadingAtPath: b) else {
            throw Mismatch(path: a)
        }
        defer { try? ha.close(); try? hb.close() }
        #if canImport(Darwin)
        // Read the copy from the drive, not from memory.
        _ = fcntl(hb.fileDescriptor, F_NOCACHE, 1)
        #endif
        let chunk = 4 * 1024 * 1024
        // Each chunk is autoreleased: without a pool a large file would pile up in memory.
        var more = true
        while more {
            try FileStats.pooled {
                let da = ha.readData(ofLength: chunk), db = hb.readData(ofLength: chunk)
                if da != db { throw Mismatch(path: a) }
                if da.isEmpty { more = false; return }
                try tick(da.count)
            }
        }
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

    func exportDockerVolume(_ name: String, to file: String, item: CleanupItem, report r: inout ActionReport) -> Bool {
        guard let docker, let tar = Shell.find("tar") else { r.failures.append((item.id, "Docker or tar not found.")); return false }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        _ = fm.createFile(atPath: file, contents: nil)
        guard let out = FileHandle(forWritingAtPath: file) else {
            r.failures.append((item.id, "Cannot write \(file).")); return false
        }
        log("Exporting volume \(item.title)…")
        let res = Shell.run(docker, ["run", "--rm", "--network", "none", "--user", "0", "--entrypoint", "tar", "-v", "\(name):/data:ro",
                                     DockerScanner.tarImage(docker), "czf", "-", "-C", "/data", "."], stdoutTo: out,
                            timeout: Shell.longTimeout)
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
        MANIFEST.txt      What was moved.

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
