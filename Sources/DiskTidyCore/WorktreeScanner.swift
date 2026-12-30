import Foundation

/// A Claude Code worktree on disk. Report only: it is never a `CleanupItem`, so nothing
/// in the selection, delete or backup paths can reach it.
public struct WorktreeReport: Identifiable, Hashable, Sendable {
    public enum State: Sendable {
        /// No uncommitted changes and every commit exists on a remote.
        case clean
        /// Uncommitted changes, or commits that are on no remote.
        case unsaved
        /// Git could not answer, so assume there may be unsaved work.
        case unknown

        public var label: String {
            switch self {
            case .clean: return "Clean and pushed"
            case .unsaved: return "Has unsaved work"
            case .unknown: return "Could not check"
            }
        }
    }

    public var id: String { path }
    public let path: String
    /// Folder name of the repository the worktree belongs to.
    public let project: String
    public let name: String
    public let branch: String?
    public let sizeBytes: Int64
    public let lastModified: Date?
    /// Changed or untracked files. Nil when git failed.
    public let uncommitted: Int?
    /// Commits reachable from HEAD that are on no remote. Nil when git failed or there is no remote.
    public let unpushed: Int?
    public let hasRemote: Bool
    public let state: State
    /// Shell command a user can copy into Terminal to remove this worktree safely.
    public var removeCommand: String {
        let escaped = path.replacingOccurrences(of: "\"", with: "\\\"")
        if let repoRoot {
            let escapedRepo = repoRoot.replacingOccurrences(of: "\"", with: "\\\"")
            return "git -C \"\(escapedRepo)\" worktree remove \"\(escaped)\""
        }
        return "git worktree remove \"\(escaped)\""
    }

    public let repoRoot: String?

    /// Why git could not be read, when `state` is `.unknown`.
    public let problem: String?
    /// One line describing what is at risk, for the row.
    public var detail: String {
        switch state {
        case .unknown: return (problem ?? "Git could not be read") + ". Check by hand before removing it."
        case .clean: return "Nothing uncommitted, and every commit is on a remote."
        case .unsaved:
            var parts: [String] = []
            if let n = uncommitted, n > 0 { parts.append("\(n) uncommitted file\(n == 1 ? "" : "s")") }
            if !hasRemote { parts.append("no remote, so no commit is backed up") }
            else if let n = unpushed, n > 0 { parts.append("\(n) commit\(n == 1 ? "" : "s") not on any remote") }
            return parts.joined(separator: ", ")
        }
    }
}

extension ClaudeScanner {
    static let worktreeMarker = "/.claude/worktrees/"

    /// Repository roots: every folder in `codeRoots`, plus working directories recorded in Claude Code transcripts.
    func worktreeRoots(codeRoots: [String]? = nil) -> [String] {
        let fm = FileManager.default
        let searchRoots = codeRoots ?? [home + "/Code"]
        var roots = Set<String>()
        for base in searchRoots {
            for child in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
                roots.insert(base + "/" + child)
            }
        }
        for folder in (try? fm.contentsOfDirectory(atPath: projectsDir)) ?? [] {
            let proj = projectsDir + "/" + folder
            guard FileStats.isDirectory(proj) else { continue }
            // Every session in a project folder shares one working directory, so the newest file will do.
            let newest = ((try? fm.contentsOfDirectory(atPath: proj)) ?? [])
                .filter { $0.hasSuffix(".jsonl") }.map { proj + "/" + $0 }
                .max { (FileStats.modified($0) ?? .distantPast) < (FileStats.modified($1) ?? .distantPast) }
            guard let file = newest, let cwd = Self.readSessionInfo(file).cwd else { continue }
            if let r = cwd.range(of: Self.worktreeMarker) { roots.insert(String(cwd[..<r.lowerBound])) }
            else { roots.insert(cwd) }
        }
        return roots.sorted()
    }

    /// Lists worktrees under `<repo>/.claude/worktrees/` AND linked git worktrees reported by
    /// `git worktree list --porcelain` for every known repository. Reads only.
    public func scanWorktrees(codeRoots: [String]? = nil) -> [WorktreeReport] {
        let fm = FileManager.default
        let git = Shell.find("git")
        var candidates: [(root: String, path: String, name: String)] = []
        var seenPaths = Set<String>()
        for root in worktreeRoots(codeRoots: codeRoots) {
            // 1. Folders under <repo>/.claude/worktrees/ (catches orphaned folders too).
            let dir = root + String(Self.worktreeMarker.dropLast())
            for name in ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted() {
                let path = dir + "/" + name
                guard FileStats.isDirectory(path), seenPaths.insert(path).inserted else { continue }
                candidates.append((root, path, name))
            }
            // 2. Any other linked git worktrees for this repository.
            if let git, FileStats.exists(root + "/.git") {
                let list = Shell.run(git, ["--no-optional-locks", "-C", root, "worktree", "list", "--porcelain"], timeout: 15)
                if list.ok {
                    let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
                    for line in list.stdout.split(separator: "\n") where line.hasPrefix("worktree ") {
                        let wtPath = String(line.dropFirst("worktree ".count))
                        let realWT = URL(fileURLWithPath: wtPath).resolvingSymlinksInPath().path
                        guard realWT != realRoot, FileStats.isDirectory(wtPath),
                              seenPaths.insert(wtPath).inserted else { continue }
                        candidates.append((root, wtPath, (wtPath as NSString).lastPathComponent))
                    }
                }
            }
        }
        var out: [WorktreeReport] = []
        for c in candidates {
            let path = c.path, root = c.root, name = c.name
            let u = FileStats.usage(of: path)
            var branch: String?, uncommitted: Int?, unpushed: Int?, hasRemote = false
            var state = WorktreeReport.State.unknown
            var problem: String? = git == nil ? "Git is not installed" : "No .git here, so this is a leftover folder that nothing tracks"
            if let git, FileStats.exists(path + "/.git") {
                // --no-optional-locks stops status from refreshing the index, so this never writes.
                let base = ["--no-optional-locks", "-C", path]
                let s = Shell.run(git, base + ["status", "--porcelain"])
                problem = s.ok ? "Git gave an incomplete answer"
                               : "Its git link points to a repository that is no longer there"
                if s.ok {
                    uncommitted = s.stdout.split(separator: "\n").count
                    let b = Shell.run(git, base + ["symbolic-ref", "--short", "-q", "HEAD"])
                    branch = b.ok ? b.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : "detached HEAD"
                }
                let r = Shell.run(git, base + ["remote"])
                hasRemote = r.ok && !r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if hasRemote {
                    let cRev = Shell.run(git, base + ["rev-list", "--count", "HEAD", "--not", "--remotes"])
                    if cRev.ok { unpushed = Int(cRev.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) }
                }
                if let n = uncommitted, r.ok, hasRemote ? unpushed != nil : true {
                    state = (n == 0 && hasRemote && unpushed == 0) ? .clean : .unsaved
                    problem = nil
                }
            }
            out.append(WorktreeReport(
                path: path, project: (root as NSString).lastPathComponent, name: name, branch: branch,
                sizeBytes: u.allocatedBytes, lastModified: u.newestModify, uncommitted: uncommitted,
                unpushed: unpushed, hasRemote: hasRemote, state: state, repoRoot: root, problem: problem))
        }
        return out.sorted { $0.sizeBytes > $1.sizeBytes }
    }
}
