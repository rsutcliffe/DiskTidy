import Foundation

/// A local APFS snapshot reported by Time Machine or macOS updates.
public struct APFSSnapshot: Identifiable, Hashable, Sendable {
    public let name: String
    public var id: String { name }
    public let dateLabel: String

    public init(name: String, dateLabel: String) {
        self.name = name
        self.dateLabel = dateLabel
    }
}

/// Summary of volume capacity, strict free space, macOS purgeable space and local snapshots.
public struct DiskSpaceInfo: Sendable, Equatable {
    public let totalBytes: Int64
    public let strictFreeBytes: Int64
    public let importantAvailableBytes: Int64
    public var purgeableBytes: Int64 { max(0, importantAvailableBytes - strictFreeBytes) }
    public let localSnapshots: [APFSSnapshot]

    public init(
        totalBytes: Int64,
        strictFreeBytes: Int64,
        importantAvailableBytes: Int64,
        localSnapshots: [APFSSnapshot]
    ) {
        self.totalBytes = totalBytes
        self.strictFreeBytes = strictFreeBytes
        self.importantAvailableBytes = importantAvailableBytes
        self.localSnapshots = localSnapshots
    }
}

/// Host disk usage and guest filesystem usage for a Colima VM profile.
public struct ColimaProfileStatus: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let running: Bool
    public let hostDiskBytes: Int64
    public let guestUsedBytes: Int64?

    public var reclaimableBytes: Int64 {
        guard running, let used = guestUsedBytes else { return 0 }
        return max(0, hostDiskBytes - used)
    }

    public init(name: String, running: Bool, hostDiskBytes: Int64, guestUsedBytes: Int64?) {
        self.name = name
        self.running = running
        self.hostDiskBytes = hostDiskBytes
        self.guestUsedBytes = guestUsedBytes
    }
}

/// Detected container runtime used to guide the user when Docker is not running.
public enum ContainerRuntime: String, Sendable, Equatable {
    case colima
    case orbStack
    case dockerDesktop
    case podman
    case docker
    case none

    public var startHint: String {
        switch self {
        case .colima:
            return "Start Colima (colima start) and rescan to include Docker images and volumes"
        case .orbStack:
            return "Open OrbStack and rescan to include Docker images and volumes"
        case .dockerDesktop:
            return "Open Docker Desktop and rescan to include Docker images and volumes"
        case .podman:
            return "Start Podman and rescan to include images and volumes"
        case .docker:
            return "Start Docker and rescan to include images and volumes"
        case .none:
            return "Docker not found"
        }
    }

    public static func detect(
        home: String = NSHomeDirectory(),
        docker: String? = Shell.find("docker"),
        colima: String? = Shell.find("colima")
    ) -> ContainerRuntime {
        detect(
            home: home,
            docker: docker,
            colima: colima,
            podman: Shell.find("podman"),
            applicationsDir: "/Applications"
        )
    }

    static func detect(
        home: String,
        docker: String?,
        colima: String?,
        podman: String?,
        applicationsDir: String
    ) -> ContainerRuntime {
        if colima != nil || FileStats.exists(home + "/.colima") {
            return .colima
        }
        if FileStats.exists(applicationsDir + "/OrbStack.app") || FileStats.exists(home + "/.orbstack") {
            return .orbStack
        }
        if FileStats.exists(applicationsDir + "/Docker.app") {
            return .dockerDesktop
        }
        if podman != nil {
            return .podman
        }
        return docker != nil ? .docker : .none
    }
}

/// Report-only representation of a dormant build or dependency folder inside a repository.
/// Never represented as a CleanupItem so automated cleanups never touch repository folders.
public struct DormantArtifact: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let project: String
    public let kind: String
    public let sizeBytes: Int64
    public let lastModified: Date?

    public init(path: String, project: String, kind: String, sizeBytes: Int64, lastModified: Date?) {
        self.path = path
        self.project = project
        self.kind = kind
        self.sizeBytes = sizeBytes
        self.lastModified = lastModified
    }
}

/// Helpers for reading APFS space, local snapshots, Colima disk bloat and dormant build folders.
public enum SystemStorage {
    static let dormantArtifactKinds = [
        "node_modules",
        ".build",
        "build/xcode",
        ".next",
        "target",
        ".venv"
    ]

    public static func parseLocalSnapshots(_ output: String) -> [APFSSnapshot] {
        let dateRegex = try? NSRegularExpression(pattern: "(\\d{4}-\\d{2}-\\d{2}-\\d{6})")
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd-HHmmss"

        var snapshots: [APFSSnapshot] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasSuffix(":") else { continue }
            guard line.hasPrefix("com.apple.") || isSnapshotIdentifier(line) else { continue }

            let dateLabel: String
            let range = NSRange(line.startIndex..., in: line)
            if let match = dateRegex?.firstMatch(in: line, range: range),
               let tokenRange = Range(match.range(at: 1), in: line),
               let parsedDate = parser.date(from: String(line[tokenRange])) {
                dateLabel = Format.date(parsedDate)
            } else if line.contains("os.update") {
                dateLabel = "macOS update"
            } else {
                dateLabel = "Unknown date"
            }

            snapshots.append(APFSSnapshot(name: line, dateLabel: dateLabel))
        }
        return snapshots
    }

    private static func isSnapshotIdentifier(_ line: String) -> Bool {
        guard line.contains("."), !line.hasPrefix("/") else { return false }
        return line.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar)
                || scalar == "."
                || scalar == "-"
                || scalar == "_"
        }
    }

    public static func diskSpace(at path: String = NSHomeDirectory()) -> DiskSpaceInfo {
        let totalBytes = FileStats.totalSpace(at: path)
        let strictFreeBytes = FileStats.freeSpace(at: path)
        var importantAvailableBytes = strictFreeBytes

        #if os(macOS)
        if let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage {
            importantAvailableBytes = important
        }
        #endif

        var localSnapshots: [APFSSnapshot] = []
        let tmutilPath = "/usr/bin/tmutil"
        if FileManager.default.isExecutableFile(atPath: tmutilPath) {
            let result = Shell.run(tmutilPath, ["listlocalsnapshots", "/"], timeout: 15)
            if result.ok {
                localSnapshots = parseLocalSnapshots(result.stdout)
            }
        }

        return DiskSpaceInfo(
            totalBytes: totalBytes,
            strictFreeBytes: strictFreeBytes,
            importantAvailableBytes: importantAvailableBytes,
            localSnapshots: localSnapshots
        )
    }

    public static func thinLocalSnapshots(bytes: Int64 = 20_000_000_000) -> Shell.Result {
        Shell.run("/usr/bin/tmutil", ["thinlocalsnapshots", "/", String(bytes), "4"], timeout: 120)
    }

    public static func parseColimaProfiles(_ jsonLines: String) -> [(name: String, running: Bool)] {
        var profiles: [(name: String, running: Bool)] = []
        for rawLine in jsonLines.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let name = object["name"] as? String, !name.isEmpty else {
                continue
            }

            let running: Bool
            if let status = object["status"] as? String {
                running = status.caseInsensitiveCompare("running") == .orderedSame
            } else if let flag = object["running"] as? Bool {
                running = flag
            } else {
                running = false
            }
            profiles.append((name: name, running: running))
        }
        return profiles
    }

    public static func parseDFUsedBytes(_ output: String) -> Int64? {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count >= 2 else { return nil }

        let header = lines[0]
        let headerLower = header.lowercased()
        let multiplier: Int64
        if headerLower.contains("1b-blocks") {
            multiplier = 1
        } else if headerLower.contains("1024-blocks") || headerLower.contains("1k-blocks") {
            multiplier = 1024
        } else if headerLower.contains("512-blocks") {
            multiplier = 512
        } else {
            return nil
        }

        let headerColumns = header.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        guard let usedIndex = headerColumns.firstIndex(of: "used"), usedIndex >= 1 else {
            return nil
        }

        let dataTokens = lines.dropFirst().flatMap {
            $0.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        if dataTokens.count > usedIndex,
           Int64(dataTokens[usedIndex - 1]) != nil,
           let usedBlocks = Int64(dataTokens[usedIndex]) {
            let (bytes, overflow) = usedBlocks.multipliedReportingOverflow(by: multiplier)
            return overflow ? nil : bytes
        }

        guard dataTokens.count >= 2 else { return nil }
        for index in 0..<(dataTokens.count - 1) {
            if Int64(dataTokens[index]) != nil, let usedBlocks = Int64(dataTokens[index + 1]) {
                let (bytes, overflow) = usedBlocks.multipliedReportingOverflow(by: multiplier)
                return overflow ? nil : bytes
            }
        }
        return nil
    }

    public static func colimaProfiles(
        home: String = NSHomeDirectory(),
        colima: String? = Shell.find("colima")
    ) -> [ColimaProfileStatus] {
        guard let colima else { return [] }
        let listResult = Shell.run(colima, ["list", "--json"], timeout: 15)
        guard listResult.ok else { return [] }

        let parsed = parseColimaProfiles(listResult.stdout)
        return parsed.map { profile in
            let diskFolderName = profile.name == "default" ? "colima" : "colima-\(profile.name)"
            let diskPath = home + "/.colima/_lima/_disks/" + diskFolderName
            let hostDiskBytes = FileStats.exists(diskPath) ? FileStats.usage(of: diskPath).allocatedBytes : 0

            var guestUsedBytes: Int64?
            if profile.running {
                let dfResult = Shell.run(
                    colima,
                    ["ssh", "--profile", profile.name, "--", "df", "-k", "/"],
                    timeout: 20
                )
                if dfResult.ok {
                    guestUsedBytes = parseDFUsedBytes(dfResult.stdout)
                }
            }

            return ColimaProfileStatus(
                name: profile.name,
                running: profile.running,
                hostDiskBytes: hostDiskBytes,
                guestUsedBytes: guestUsedBytes
            )
        }
    }

    public static func scanDormantArtifacts(
        codeRoots: [String],
        minAgeDays: Int = 60,
        minBytes: Int64 = 100 * 1024 * 1024,
        now: Date = Date()
    ) -> [DormantArtifact] {
        let fm = FileManager.default
        let cutoff = now.addingTimeInterval(-Double(minAgeDays) * 86400)
        var seenRepos = Set<String>()
        var results: [DormantArtifact] = []

        for root in codeRoots {
            guard FileStats.isDirectory(root),
                  let children = try? fm.contentsOfDirectory(atPath: root) else {
                continue
            }

            for child in children {
                guard !child.hasPrefix(".") else { continue }
                let repoPath = root + "/" + child
                let canonicalRepo = (repoPath as NSString).standardizingPath
                guard FileStats.isDirectory(repoPath), seenRepos.insert(canonicalRepo).inserted else {
                    continue
                }

                let repoActivityDate = FileStats.modified(repoPath + "/.git/HEAD")
                    ?? FileStats.modified(repoPath)
                if let repoActivityDate, repoActivityDate >= cutoff {
                    continue
                }

                for kind in dormantArtifactKinds {
                    let artifactPath = repoPath + "/" + kind
                    guard FileStats.isDirectory(artifactPath) else { continue }

                    let usage = FileStats.usage(of: artifactPath)
                    guard usage.allocatedBytes >= minBytes else { continue }

                    guard let newest = usage.newestModify ?? FileStats.modified(artifactPath),
                          newest < cutoff else {
                        continue
                    }

                    results.append(DormantArtifact(
                        path: artifactPath,
                        project: child,
                        kind: kind,
                        sizeBytes: usage.allocatedBytes,
                        lastModified: newest
                    ))
                }
            }
        }

        return results.sorted {
            if $0.sizeBytes != $1.sizeBytes { return $0.sizeBytes > $1.sizeBytes }
            return $0.path < $1.path
        }
    }

    /// Read-only sorted breakdown of immediate children inside `path` for interactive drill-down.
    public static func folderBreakdown(at path: String, maxItems: Int = 30) -> [FolderChild] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: path) else { return [] }
        var children: [FolderChild] = []
        for name in names {
            let childPath = path == "/" ? "/" + name : path + "/" + name
            guard let info = FileStats.info(childPath) else { continue }
            let size: Int64
            let mod: Date?
            if info.isDir {
                let u = FileStats.usage(of: childPath)
                size = u.allocatedBytes
                mod = u.newestModify ?? info.mtime
            } else {
                size = info.blocks
                mod = info.mtime
            }
            guard size > 0 else { continue }
            children.append(FolderChild(path: childPath, name: name, sizeBytes: size, isDirectory: info.isDir, lastModified: mod))
        }
        return Array(children.sorted { $0.sizeBytes > $1.sizeBytes }.prefix(maxItems))
    }

    /// Read-only self-check verifying tool availability and live running-app detection on this Mac.
    public static func runDiagnostics(home: String = NSHomeDirectory(), shell: any ShellRunning = SystemShell()) -> [DiagnosticCheck] {
        var checks: [DiagnosticCheck] = []
        for tool in ["pgrep", "tar", "git", "docker", "colima"] {
            if let path = shell.find(tool) {
                checks.append(DiagnosticCheck(name: tool, status: .ok, detail: path))
            } else {
                checks.append(DiagnosticCheck(name: tool, status: tool == "pgrep" || tool == "tar" ? .warning : .info,
                                              detail: "Not found on search paths"))
            }
        }
        let claudeCode = Shell.isClaudeCodeRunning()
        checks.append(DiagnosticCheck(name: "Claude Code process check", status: .info,
                                      detail: claudeCode ? "Running (Claude Code items locked)" : "Not running"))
        let xcode = Shell.isRunning(processNamed: "Xcode") || Shell.isRunning(processNamed: "xcodebuild")
        checks.append(DiagnosticCheck(name: "Xcode / xcodebuild check", status: .info,
                                      detail: xcode ? "Running (Xcode items locked)" : "Not running"))
        let install = Shell.isInstallRunning()
        checks.append(DiagnosticCheck(name: "Package install / CI check", status: .info,
                                      detail: install ? "Active install detected (package caches locked)" : "Idle"))
        let runtime = ContainerRuntime.detect(home: home, docker: shell.find("docker"), colima: shell.find("colima"))
        let dockerStatus = DockerScanner(docker: shell.find("docker"), shell: shell).status()
        checks.append(DiagnosticCheck(name: "Docker runtime (\(runtime.rawValue))",
                                      status: dockerStatus == .ready ? .ok : .info,
                                      detail: dockerStatus == .ready ? "Daemon reachable" : runtime.startHint))
        let space = diskSpace(at: home)
        checks.append(DiagnosticCheck(name: "APFS snapshots (tmutil)", status: .info,
                                      detail: "\(space.localSnapshots.count) local snapshot(s), \(Format.bytes(space.purgeableBytes)) purgeable"))
        return checks
    }
}

/// Immediate child entry returned by `SystemStorage.folderBreakdown`.
public struct FolderChild: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let sizeBytes: Int64
    public let isDirectory: Bool
    public let lastModified: Date?

    public init(path: String, name: String, sizeBytes: Int64, isDirectory: Bool, lastModified: Date?) {
        self.path = path; self.name = name; self.sizeBytes = sizeBytes
        self.isDirectory = isDirectory; self.lastModified = lastModified
    }
}

/// One row from `SystemStorage.runDiagnostics`.
public struct DiagnosticCheck: Identifiable, Hashable, Sendable {
    public enum Status: String, Sendable { case ok, warning, info }
    public var id: String { name }
    public let name: String
    public let status: Status
    public let detail: String

    public init(name: String, status: Status, detail: String) {
        self.name = name; self.status = status; self.detail = detail
    }
}
