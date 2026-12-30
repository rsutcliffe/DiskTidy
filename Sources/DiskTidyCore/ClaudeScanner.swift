import Foundation

/// Finds Claude Desktop and Claude Code data that can be removed, applying the
/// same protection rules as the clean-up scripts (v3.1).
public struct ClaudeScanner {
    public let home: String
    public let rules: TranscriptRules
    public let now: Date
    /// Folder sizes already measured (for example from `du`), avoiding redundant walks in `Monitor`.
    let measured: [String: Int64]

    public init(home: String = NSHomeDirectory(), rules: TranscriptRules = TranscriptRules(),
                now: Date = Date(), measured: [String: Int64] = [:]) {
        self.home = home; self.rules = rules; self.now = now; self.measured = measured
    }

    private func usage(_ path: String) -> DiskUsage {
        measured[path].map { DiskUsage(allocatedBytes: $0) } ?? FileStats.usage(of: path)
    }

    var appDir: String { home + "/Library/Application Support/Claude" }
    var bundleDir: String { appDir + "/vm_bundles/claudevm.bundle" }
    var logDir: String { home + "/Library/Logs/Claude" }
    var codeDir: String { home + "/.claude" }
    var projectsDir: String { codeDir + "/projects" }

    /// VM files that identify the machine or hold Cowork session data. Never deleted.
    public static let vmKeepFiles: Set<String> = [
        "sessiondata.img", "macAddress", "gvisorMacAddress", "machineIdentifier", "efivars.fd", "vmIP",
    ]

    /// Paths that are never offered, whatever the rules say.
    public func isProtected(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        if path.contains("/memory/") || name == "memory" { return true }
        let protectedCodeDirs = ["/plugins", "/skills", "/settings", "/agents", "/commands", "/hooks", "/rules"]
        if protectedCodeDirs.contains(where: { path == codeDir + $0 || path.hasPrefix(codeDir + $0 + "/") }) { return true }
        if path.hasPrefix(codeDir + "/settings") { return true }
        if path == home + "/.claude.json" || name == "claude_desktop_config.json" || name == "CLAUDE.md" { return true }
        if path.contains("scratch-workspaces") { return true }
        if path.hasPrefix(appDir + "/vm_bundles/"), Self.vmKeepFiles.contains(name) { return true }
        return false
    }

    /// The first protected path at or inside `path`, if any. Folders are checked all the way down.
    public func protectedPath(within path: String) -> String? {
        if isProtected(path) { return path }
        guard FileStats.isDirectory(path), let walker = FileManager.default.enumerator(atPath: path) else { return nil }
        while let rel = FileStats.pooled({ walker.nextObject() as? String }) {
            let p = path + "/" + rel
            if isProtected(p) { return p }
        }
        return nil
    }

    public func scan() -> (items: [CleanupItem], protected: [ProtectedSummary]) {
        var items: [CleanupItem] = []
        items += scanVM()
        items += scanSessionData()
        items += scanCaches()
        items += scanLogs()
        let (t, p) = scanTranscripts()
        items += t
        items += scanDebug()
        return (items.filter { $0.sizeBytes > 0 }, p)
    }

    // MARK: VM image

    static let vmDescriptions: [String: String] = [
        "rootfs.img": "The Linux system disk for Claude Desktop's sandbox virtual machine, which runs Cowork and agent tasks. It grows with use and is never trimmed.",
        "rootfs.img.zst": "A compressed copy of the VM's starting system disk, used to rebuild it.",
        "initrd": "The VM's start-up file system, loaded while the virtual machine boots.",
        "initrd-micro": "A smaller start-up file system for the lightweight VM mode.",
        "vmlinuz": "The Linux kernel the sandbox VM boots.",
    ]

    func scanVM() -> [CleanupItem] {
        var out: [CleanupItem] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: bundleDir)) ?? []
        for name in names.sorted() {
            let path = bundleDir + "/" + name
            if isProtected(path) { continue }
            let u = FileStats.usage(of: path)
            out.append(CleanupItem(
                id: path, category: .vmImage, title: name, paths: [path],
                sizeBytes: u.allocatedBytes, lastAccessed: u.newestAccess, lastModified: u.newestModify,
                contents: Self.vmDescriptions[name] ?? "An unrecognised file in Claude Desktop's sandbox virtual machine folder.",
                whySafe: Self.vmDescriptions[name] != nil
                    ? "Claude Desktop downloads a fresh copy (about 10 GB) the next time it needs the VM. Your Cowork session data and the VM's identity files are kept separately and never touched."
                    : "Not a file this app recognises, so back it up rather than deleting it.",
                safety: Self.vmDescriptions[name] != nil ? .safe : .backupFirst, location: path))
        }
        let warm = appDir + "/vm_bundles/warm"
        if FileStats.exists(warm) {
            let u = FileStats.usage(of: warm)
            out.append(CleanupItem(
                id: warm, category: .vmImage, title: "warm", paths: [warm],
                sizeBytes: u.allocatedBytes, lastAccessed: u.newestAccess, lastModified: u.newestModify,
                contents: "A pre-started VM cache that makes agent tasks open faster.",
                whySafe: "Rebuilt automatically when Claude Desktop next launches.",
                safety: .safe, location: warm))
        }
        return out
    }

    // MARK: Session data (move only)

    func scanSessionData() -> [CleanupItem] {
        var out: [CleanupItem] = []
        let sd = bundleDir + "/sessiondata.img"
        if FileStats.exists(sd) {
            let u = FileStats.usage(of: sd)
            out.append(CleanupItem(
                id: sd, category: .sessionData, title: "sessiondata.img", paths: [sd],
                sizeBytes: u.allocatedBytes, lastAccessed: u.newestAccess, lastModified: u.newestModify,
                contents: "Your Claude Cowork session history, tasks and the packages installed inside the VM.",
                whySafe: "Not rebuilt automatically, so it can only be moved to a backup. Restore it into the VM folder once Claude has re-downloaded the VM if you want your Cowork history back.",
                safety: .moveOnly, location: sd))
        }
        let earlier = home + "/ClaudeVMBackup"
        if FileStats.isDirectory(earlier) {
            let u = FileStats.usage(of: earlier)
            out.append(CleanupItem(
                id: earlier, category: .sessionData, title: "ClaudeVMBackup", paths: [earlier],
                sizeBytes: u.allocatedBytes, lastAccessed: u.newestAccess, lastModified: u.newestModify,
                contents: "Cowork session data set aside by an earlier clean-up, waiting to be restored.",
                whySafe: "Holds data that cannot be rebuilt, so it can only be moved to a backup drive.",
                safety: .moveOnly, location: earlier))
        }
        return out
    }

    // MARK: Caches and logs

    func scanCaches() -> [CleanupItem] {
        let caches: [(String, String)] = [
            ("Cache", "Web content Claude Desktop has downloaded and kept for speed, such as images and scripts."),
            ("Code Cache", "Compiled JavaScript kept so the app starts faster."),
            ("GPUCache", "Graphics shaders compiled for your Mac's GPU."),
            ("DawnGraphiteCache", "Graphics pipeline cache used by the app's rendering engine."),
            ("DawnWebGPUCache", "WebGPU shader cache used by the app's rendering engine."),
        ]
        return caches.compactMap { name, desc in
            let path = appDir + "/" + name
            guard FileStats.exists(path) else { return nil }
            let u = usage(path)
            return CleanupItem(
                id: path, category: .appCache, title: name, paths: [path],
                sizeBytes: u.allocatedBytes, lastAccessed: u.newestAccess, lastModified: u.newestModify,
                contents: desc,
                whySafe: "A cache only. The app rebuilds it automatically, and your conversations live on Anthropic's servers, not here.",
                safety: .safe, location: path)
        }
    }

    func scanLogs() -> [CleanupItem] {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: logDir)) ?? []).sorted().map { logDir + "/" + $0 }
        guard !files.isEmpty else { return [] }
        let u = measured[logDir].map { DiskUsage(allocatedBytes: $0) } ?? FileStats.usage(of: files)
        return [CleanupItem(
            id: logDir, category: .appLogs, title: "Claude Desktop logs (\(files.count) files)", paths: files,
            sizeBytes: u.allocatedBytes, lastAccessed: u.newestAccess, lastModified: u.newestModify,
            contents: "Diagnostic logs from the Desktop app and its VM, including VM start-up and Cowork daemon logs.",
            whySafe: "Only useful when reporting a bug. New logs start again automatically.",
            safety: .safe, location: logDir)]
    }

    func scanDebug() -> [CleanupItem] {
        var out: [CleanupItem] = []
        let dir = codeDir + "/debug"
        let cutoff = now.addingTimeInterval(-Double(rules.minAgeDays) * 86400)
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
            .sorted()
            .map { dir + "/" + $0 }
            .filter { (FileStats.modified($0) ?? now) < cutoff }
        if !files.isEmpty {
            let u = FileStats.usage(of: files)
            out.append(CleanupItem(
                id: dir, category: .codeDebug, title: "Debug logs older than \(rules.minAgeDays) days (\(files.count) files)",
                paths: files, sizeBytes: u.allocatedBytes, lastAccessed: u.newestAccess, lastModified: u.newestModify,
                contents: "Claude Code's internal debug output from past sessions.",
                whySafe: "Diagnostic only. Nothing reads these files again once a session has ended.",
                safety: .safe, location: dir))
        }
        let extraDirs: [(String, String, String)] = [
            ("paste-cache", "Claude Code paste cache", "Temporary pasted text and snippets saved by past sessions."),
            ("image-cache", "Claude Code image cache", "Temporary images cached from past sessions."),
            ("shell-snapshots", "Claude Code shell snapshots", "Saved shell environment snapshots from past sessions."),
        ]
        for (sub, title, desc) in extraDirs {
            let subDir = codeDir + "/" + sub
            let old = ((try? FileManager.default.contentsOfDirectory(atPath: subDir)) ?? [])
                .sorted()
                .map { subDir + "/" + $0 }
                .filter { !isProtected($0) && (FileStats.modified($0) ?? now) < cutoff }
            guard !old.isEmpty else { continue }
            let u = FileStats.usage(of: old)
            out.append(CleanupItem(
                id: subDir, category: .codeDebug, title: "\(title) (\(old.count) files)",
                paths: old, sizeBytes: u.allocatedBytes, lastAccessed: u.newestAccess, lastModified: u.newestModify,
                contents: desc,
                whySafe: "Older than \(rules.minAgeDays) days. Safe to remove while Claude Code is closed.",
                safety: .safe, location: subDir))
        }
        // Old native Claude Code versions: always keep the newest version.
        let versionsDir = home + "/.local/share/claude/versions"
        let versions = ((try? FileManager.default.contentsOfDirectory(atPath: versionsDir)) ?? [])
            .map { versionsDir + "/" + $0 }
            .filter { !isProtected($0) }
            .sorted { (FileStats.modified($0) ?? .distantPast) > (FileStats.modified($1) ?? .distantPast) }
        if versions.count > 1 {
            let oldVersions = Array(versions.dropFirst()).sorted()
            let u = FileStats.usage(of: oldVersions)
            if u.allocatedBytes > 0 {
                out.append(CleanupItem(
                    id: versionsDir, category: .codeDebug,
                    title: "Old Claude Code versions (\(oldVersions.count) kept behind newest)",
                    paths: oldVersions, sizeBytes: u.allocatedBytes, lastAccessed: u.newestAccess, lastModified: u.newestModify,
                    contents: "Previous native Claude Code binaries left after updates.",
                    whySafe: "The newest version is kept. Removing older copies only frees space.",
                    safety: .safe, location: versionsDir))
            }
        }
        return out
    }

    // MARK: Transcripts

    /// Details pulled from the first lines of a transcript.
    struct SessionInfo { var cwd: String?; var firstPrompt: String? }

    static func readSessionInfo(_ path: String) -> SessionInfo {
        var info = SessionInfo()
        guard let h = FileHandle(forReadingAtPath: path) else { return info }
        defer { try? h.close() }
        let data = h.readData(ofLength: 512 * 1024)
        for line in data.split(separator: UInt8(ascii: "\n")).prefix(400) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            if info.cwd == nil, let c = obj["cwd"] as? String { info.cwd = c }
            if info.firstPrompt == nil, obj["type"] as? String == "user",
               let msg = obj["message"] as? [String: Any] {
                var text: String?
                if let s = msg["content"] as? String { text = s }
                else if let parts = msg["content"] as? [[String: Any]] {
                    text = parts.first(where: { $0["type"] as? String == "text" })?["text"] as? String
                }
                if let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
                   !t.hasPrefix("<") {   // skip system-injected blocks such as <command-name>
                    info.firstPrompt = t
                }
            }
            if info.cwd != nil && info.firstPrompt != nil { break }
        }
        return info
    }

    /// "Acme › demo-video" from a working-directory path.
    static func projectLabel(cwd: String?, folder: String) -> String {
        if let cwd {
            let parts = cwd.split(separator: "/").map(String.init)
            if let i = parts.firstIndex(of: "worktrees"), i >= 2, i + 1 < parts.count {
                return parts[i - 2] + " › " + parts[i + 1]
            }
            if let last = parts.last { return last }
        }
        return folder
    }

    static func shorten(_ s: String, _ n: Int) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > n ? String(one.prefix(n)) + "…" : one
    }

    func scanTranscripts() -> ([CleanupItem], [ProtectedSummary]) {
        var items: [CleanupItem] = []
        var kept: [String: (Int, Int64)] = [:]
        let fm = FileManager.default
        let projects = (try? fm.contentsOfDirectory(atPath: projectsDir)) ?? []

        for folder in projects {
            let proj = projectsDir + "/" + folder
            guard FileStats.isDirectory(proj) else { continue }
            let sessions = ((try? fm.contentsOfDirectory(atPath: proj)) ?? [])
                .filter { $0.hasSuffix(".jsonl") }
                .map { proj + "/" + $0 }
                .sorted { (FileStats.modified($0) ?? .distantPast) > (FileStats.modified($1) ?? .distantPast) }

            for (index, file) in sessions.enumerated() {
                let rank = index + 1
                let mtime = FileStats.modified(file) ?? now
                let ageDays = Int(now.timeIntervalSince(mtime) / 86400)
                let sid = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
                var paths = [file]
                let sessionDir = proj + "/" + sid
                if FileStats.isDirectory(sessionDir) { paths.append(sessionDir) }
                let history = codeDir + "/file-history/" + sid
                if FileStats.isDirectory(history) { paths.append(history) }
                paths = paths.filter { !isProtected($0) }
                // Measure (including access dates) before reading the file, so reading it cannot change the result.
                let u = FileStats.usage(of: paths)
                let info = Self.readSessionInfo(file)
                let folderGone = info.cwd.map { !FileStats.isDirectory($0) } ?? false

                var reason: String?
                if now.timeIntervalSince(mtime) < 86400 { reason = "Changed in the last 24 hours" }
                else if rank <= rules.keepNewest { reason = "Newest \(rules.keepNewest) in project" }
                else if ageDays <= rules.minAgeDays { reason = "Used in last \(rules.minAgeDays) days" }
                else if !folderGone && ageDays <= rules.liveProjectDays { reason = "Project folder still exists" }

                if let reason {
                    let k = kept[reason] ?? (0, 0)
                    kept[reason] = (k.0 + 1, k.1 + u.allocatedBytes)
                    continue
                }

                let label = Self.projectLabel(cwd: info.cwd, folder: folder)
                let prompt = info.firstPrompt.map { "Started with: \u{201C}\(Self.shorten($0, 140))\u{201D}" }
                    ?? "A Claude Code conversation."
                let extras = paths.count > 1 ? " Includes \(paths.count - 1) linked folder(s) of tool output and file checkpoints." : ""
                let why = folderGone
                    ? "The project folder (\(info.cwd ?? "unknown")) no longer exists, and the session is \(ageDays) days old. Removing it only loses the option to resume or reread this conversation. Your code is untouched."
                    : "Not used for \(ageDays) days and not among the newest \(rules.keepNewest) sessions in this project. Removing it only loses the option to resume or reread this conversation. Your code is untouched."
                items.append(CleanupItem(
                    id: file, category: .codeTranscripts, title: label, paths: paths,
                    sizeBytes: u.allocatedBytes, lastAccessed: u.newestAccess, lastModified: u.newestModify,
                    contents: prompt + extras, whySafe: why, safety: .backupFirst, location: file))
            }
        }
        let summary = kept.map { ProtectedSummary(reason: $0.key, count: $0.value.0, bytes: $0.value.1) }
            .sorted { $0.bytes > $1.bytes }
        return (items, summary)
    }
}
