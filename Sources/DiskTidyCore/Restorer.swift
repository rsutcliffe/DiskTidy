import Foundation

/// One backup made by `Cleaner.moveToBackup`, read back from its MANIFEST.txt.
public struct BackupSet: Identifiable, Hashable, Sendable {
    public var id: String { folder }
    public let folder: String
    public let date: Date?
    /// Original absolute paths that were copied under `<folder>/files`.
    public let files: [String]
    public let dockerImages: [(title: String, file: String)]
    public let dockerVolumes: [(name: String, file: String)]

    public var itemCount: Int { files.count + dockerImages.count + dockerVolumes.count }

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
                  dockerVolumes: dockerVolumes.filter { ids.contains("volume:" + $0.name) })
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
    public var log: (String) -> Void = { _ in }
    public var claudeDesktopRunning: () -> Bool = { Shell.isRunning(processNamed: "Claude") }
    public var claudeCodeRunning: () -> Bool = { Shell.isClaudeCodeRunning() }

    public init(home: String = NSHomeDirectory(), docker: String? = Shell.find("docker")) {
        self.home = home; self.docker = docker
    }

    // MARK: Find

    /// Backups under `<destination>/DiskTidyBackup`, newest first. `destination` may be the drive or that folder.
    public static func findBackups(in destination: String) -> [BackupSet] {
        let root = (destination as NSString).lastPathComponent == "DiskTidyBackup" ? destination : destination + "/DiskTidyBackup"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted(by: >)
        return names.compactMap { parse(folder: root + "/" + $0) }
    }

    static func parse(folder: String) -> BackupSet? {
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
        return BackupSet(folder: folder, date: f.date(from: (folder as NSString).lastPathComponent),
                         files: files, dockerImages: images, dockerVolumes: volumes)
    }

    // MARK: Restore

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
        /// Why an app that is running makes a path unsafe to write.
        func inUse(_ p: String) -> String? {
            let desktop = [home + "/Library/Application Support/Claude", home + "/Library/Logs/Claude"]
            if desktop.contains(where: { p.hasPrefix($0) }) && claudeDesktopRunning() { return "Claude Desktop is running" }
            if p.hasPrefix(home + "/.claude") && claudeCodeRunning() { return "Claude Code is running" }
            return nil
        }
        for p in set.files where !valid.contains(p) {
            r.failures.append("\(p): refused, it is outside your home folder.")
        }

        let need = valid.reduce(Int64(0)) { $0 + FileStats.usage(of: filesRoot + $1).apparentBytes }
        let free = FileStats.freeSpace(at: home)
        if need > free - free / 20 { throw RestoreError.notEnoughSpace(need: need, free: free) }

        for p in valid {
            let src = filesRoot + p
            if let why = inUse(p) { r.failures.append("\(p): \(why), so it was not restored."); continue }
            let parent = real((p as NSString).deletingLastPathComponent)
            guard parent == realHome || parent.hasPrefix(realHome + "/") else {
                r.failures.append("\(p): refused, a link leads it outside your home folder."); continue
            }
            guard FileStats.exists(src) else { r.failures.append("\(p): not found in the backup."); continue }
            guard !FileStats.exists(p) else {
                r.skipped.append("\(p): something is already there, so it was not overwritten."); continue
            }
            do {
                log("Restoring \(p)…")
                try fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try fm.copyItem(atPath: src, toPath: p)
                Cleaner.flushToDisk(p)
                try Cleaner.compareTrees(src, p)
                r.restored.append(p); r.bytesRestored += FileStats.usage(of: p).allocatedBytes
            } catch {
                // We created this copy, so removing it leaves things as they were.
                try? fm.removeItem(atPath: p)
                r.failures.append("\(p): \(error). The partial copy was removed; the backup is untouched.")
            }
        }

        for (title, file) in set.dockerImages { restoreImage(title, file, into: &r) }
        for (name, file) in set.dockerVolumes { restoreVolume(name, file, into: &r) }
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

    func restoreVolume(_ name: String, _ file: String, into r: inout RestoreReport) {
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
            r.failures.append("Volume \(name): could not create it. Is Colima running?"); return
        }
        log("Restoring volume \(name)…")
        let res = Shell.run(docker, ["run", "--rm", "-i", "--network", "none", "--user", "0", "--entrypoint", "tar",
                                     "-v", "\(name):/data", DockerScanner.tarImage(docker), "xzf", "-", "-C", "/data"],
                            stdinFrom: input, timeout: Shell.longTimeout)
        if res.ok { r.restored.append("Docker volume \(name)") }
        else {
            // We created this volume a moment ago, so removing it leaves things as they were.
            Shell.run(docker, ["volume", "rm", name])
            r.failures.append("Volume \(name): \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)). The partial volume was removed.")
        }
    }
}
