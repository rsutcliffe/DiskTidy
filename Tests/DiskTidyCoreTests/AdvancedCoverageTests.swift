import XCTest
@testable import DiskTidyCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private final class MockShell: ShellRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(executable: String, args: [String])] = []
    var tools: [String: String]
    var handler: (String, [String]) -> Shell.Result

    init(
        tools: [String: String] = ["/usr/bin/tar": "/usr/bin/tar"],
        handler: @escaping (String, [String]) -> Shell.Result = { _, _ in
            Shell.Result(status: 0, stdout: "", stderr: "")
        }
    ) {
        self.tools = tools
        self.handler = handler
    }

    var calls: [(executable: String, args: [String])] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    func find(_ tool: String) -> String? {
        tools[tool]
    }

    @discardableResult
    func run(
        _ executable: String,
        _ args: [String],
        stdoutTo file: FileHandle?,
        stdinFrom input: FileHandle?,
        timeout: TimeInterval
    ) -> Shell.Result {
        lock.lock()
        _calls.append((executable, args))
        lock.unlock()
        return handler(executable, args)
    }
}

final class AdvancedCoverageTests: XCTestCase {
    private var baseDir = ""
    private var home = ""
    private var dest = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        let root = (NSTemporaryDirectory() as NSString).resolvingSymlinksInPath
        baseDir = root + "/dt-advanced-" + UUID().uuidString
        home = baseDir + "/home"
        dest = baseDir + "/backup-dest"
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: baseDir)
    }

    private func makeCleaner(shell: any ShellRunning = SystemShell(), docker: String? = nil) -> Cleaner {
        let c = Cleaner(home: home, docker: docker, colima: nil, shell: shell)
        c.claudeDesktopRunning = { false }
        c.claudeCodeRunning = { false }
        c.xcodeRunning = { false }
        c.installRunning = { false }
        c.dockerBuildRunning = { false }
        c.editorRunning = { _ in false }
        return c
    }

    private func makeRestorer(shell: any ShellRunning = SystemShell(), docker: String? = nil) -> Restorer {
        let r = Restorer(home: home, docker: docker, shell: shell)
        r.claudeDesktopRunning = { false }
        r.claudeCodeRunning = { false }
        r.xcodeRunning = { false }
        r.installRunning = { false }
        return r
    }

    private func writeNonZeroFile(at path: String, bytes: Int) throws {
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let chunkSize = min(bytes, 1024 * 1024)
        let chunk = Data((0..<chunkSize).map { UInt8(truncatingIfNeeded: ($0 &* 31) &+ 1) })
        fm.createFile(atPath: path, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var remaining = bytes
        while remaining > 0 {
            let n = min(remaining, chunk.count)
            if n == chunk.count {
                try handle.write(contentsOf: chunk)
            } else {
                try handle.write(contentsOf: chunk.prefix(n))
            }
            remaining -= n
        }
    }

    // MARK: 1. ExFAT symlink tar-archive backup, verify, tamper check, and restore

    func testExFATSymlinkArchiveBackupVerifyAndRestore() throws {
        let cacheDir = home + "/Library/Application Support/Claude/Cache"
        try fm.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)

        let regularFile = cacheDir + "/data_0"
        let payload = Data("cached-payload-bytes-0123456789".utf8)
        XCTAssertTrue(fm.createFile(atPath: regularFile, contents: payload))

        let linkTarget = "data_0"
        let symlinkPath = cacheDir + "/current_link"
        try fm.createSymbolicLink(atPath: symlinkPath, withDestinationPath: linkTarget)

        let items = ClaudeScanner(home: home).scanCaches().filter { $0.title == "Cache" }
        XCTAssertEqual(items.count, 1)

        let cleaner = makeCleaner()
        cleaner.allowSameDisk = true
        cleaner.forceTarForSymlinks = true

        let report = try cleaner.moveToBackup(items, destination: dest)
        XCTAssertEqual(report.completed, [cacheDir])
        XCTAssertTrue(report.failures.isEmpty, "Unexpected moveToBackup failures: \(report.failures)")
        XCTAssertFalse(FileStats.exists(cacheDir), "Original Cache directory should be removed after verified backup")

        let backupFolder = try XCTUnwrap(report.backupFolder)
        let archivesDir = backupFolder + "/archives"
        let archiveFiles = try fm.contentsOfDirectory(atPath: archivesDir).filter { $0.hasSuffix(".tar") }
        XCTAssertEqual(archiveFiles.count, 1, "Expected one .tar archive under archives/")

        let manifest = try XCTUnwrap(BackupManifest.load(from: backupFolder))
        XCTAssertEqual(manifest.files.count, 1)
        let entry = manifest.files[0]
        XCTAssertEqual(entry.archiveFile, archiveFiles[0])
        XCTAssertNotNil(entry.sha256)
        XCTAssertFalse(entry.sha256?.isEmpty ?? true)

        let sets = Restorer.findBackups(in: dest)
        let backupSet = try XCTUnwrap(sets.first)
        let restorer = makeRestorer()

        let verifyOK = restorer.verify(backupSet)
        XCTAssertTrue(verifyOK.ok, "Untampered archive should verify cleanly: \(verifyOK.failures)")
        XCTAssertEqual(verifyOK.verified, 1)
        XCTAssertEqual(verifyOK.unhashed, 0)

        // Copy backup to a separate destination before tampering so the original stays intact for restore.
        let tamperedDest = baseDir + "/tampered-dest"
        let tamperedBackupFolder = tamperedDest + "/DiskTidyBackup/" + (backupFolder as NSString).lastPathComponent
        try fm.createDirectory(atPath: (tamperedBackupFolder as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try fm.copyItem(atPath: backupFolder, toPath: tamperedBackupFolder)

        let tamperedTar = tamperedBackupFolder + "/archives/" + archiveFiles[0]
        var tamperedData = try Data(contentsOf: URL(fileURLWithPath: tamperedTar))
        XCTAssertFalse(tamperedData.isEmpty)
        tamperedData[0] ^= 0xFF
        try tamperedData.write(to: URL(fileURLWithPath: tamperedTar))

        let tamperedSet = try XCTUnwrap(Restorer.findBackups(in: tamperedDest).first)
        let verifyTampered = restorer.verify(tamperedSet)
        XCTAssertFalse(verifyTampered.ok)
        XCTAssertFalse(verifyTampered.failures.isEmpty)

        // Restore the untampered backup and verify both regular file and POSIX symlink are intact.
        let restoreReport = try restorer.restore(backupSet)
        XCTAssertTrue(restoreReport.failures.isEmpty, "Unexpected restore failures: \(restoreReport.failures)")
        XCTAssertEqual(restoreReport.restored, [cacheDir])

        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: regularFile)), payload)
        XCTAssertEqual(FileStats.info(symlinkPath)?.isLink, true)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: symlinkPath), linkTarget)
    }

    // MARK: 2. FamilyKey regrowth across rotated Docker tags and DerivedData hashes

    func testFamilyKeyRegrowthMatchesRotatedDockerTagsAndDerivedDataHashes() {
        let dockerItem = CleanupItem(
            id: "image:sha256:111111111111",
            category: .dockerImages,
            kind: .dockerImage(id: "sha256:111111111111", refs: ["ghcr.io/supabase/storage-api:v1.70.0"]),
            title: "ghcr.io/supabase/storage-api:v1.70.0",
            paths: [],
            sizeBytes: 2 << 30,
            lastAccessed: nil,
            lastModified: nil,
            contents: "Storage API",
            whySafe: "Unused",
            safety: .safe,
            location: "Docker image sha256:1111111"
        )
        XCTAssertEqual(dockerItem.familyKey, "docker:ghcr.io/supabase/storage-api")

        let derivedItem = CleanupItem(
            id: "/Users/test/Library/Developer/Xcode/DerivedData/MyApp-abcdefghijkl",
            category: .xcodeData,
            kind: .files,
            title: "MyApp-abcdefghijkl",
            paths: ["/Users/test/Library/Developer/Xcode/DerivedData/MyApp-abcdefghijkl"],
            sizeBytes: 1 << 30,
            lastAccessed: nil,
            lastModified: nil,
            contents: "Build output",
            whySafe: "Rebuilt",
            safety: .safe,
            location: "/Users/test/Library/Developer/Xcode/DerivedData/MyApp-abcdefghijkl"
        )
        XCTAssertEqual(derivedItem.familyKey, "xcode:MyApp")

        let cleanupsFile = baseDir + "/cleanups.json"
        let now = Date()
        let recorded = Cleanup(
            date: now.addingTimeInterval(-3 * 86400),
            itemID: "image:sha256:oldid",
            familyKey: "docker:ghcr.io/supabase/storage-api",
            title: "ghcr.io/supabase/storage-api:v1.60.0",
            bytes: 2 << 30,
            action: "Deleted"
        )
        Cleanup.record([recorded], to: cleanupsFile, now: now)
        let loaded = Cleanup.load(cleanupsFile)
        XCTAssertEqual(loaded.count, 1)

        let regrowth = Cleanup.regrowth(
            of: "image:sha256:newid",
            familyKey: "docker:ghcr.io/supabase/storage-api",
            bytes: 2 << 30,
            in: loaded,
            now: now
        )
        XCTAssertNotNil(regrowth)
        XCTAssertTrue(regrowth?.contains("after you cleared it") ?? false)
    }

    // MARK: 3. MockShell Docker failure safety and stopped containers

    func testMockShellDockerFailureSafetyAndStoppedContainers() {
        let dockerPath = "/usr/local/bin/docker"

        // Subtest 1: `docker ps -aq` failure must yield 0 images (never risk offering images in use).
        let failingShell = MockShell(tools: ["docker": dockerPath]) { _, args in
            if args.starts(with: ["info"]) {
                return Shell.Result(status: 0, stdout: "27.0.0\n", stderr: "")
            }
            if args == ["system", "df", "-v"] {
                return Shell.Result(status: 0, stdout: "", stderr: "")
            }
            if args == ["ps", "-aq"] {
                return Shell.Result(status: 1, stdout: "", stderr: "cannot list containers")
            }
            if args.starts(with: ["image", "ls"]) {
                let row = #"{"ID":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","Repository":"node","Tag":"20","Size":"500MB","CreatedAt":"2026-10-01T10:00:00Z"}"#
                return Shell.Result(status: 0, stdout: row + "\n", stderr: "")
            }
            return Shell.Result(status: 0, stdout: "", stderr: "")
        }
        let failingScanner = DockerScanner(docker: dockerPath, shell: failingShell)
        let images = failingScanner.scan(categories: [.dockerImages])
        XCTAssertTrue(images.isEmpty, "Failed `docker ps -aq` must return 0 images for safety")

        // Subtest 2: Stopped container parsing + safe `docker container rm <id>` (never `-f`).
        let containerID = "abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890"
        let containerShell = MockShell(tools: ["docker": dockerPath]) { _, args in
            if args.starts(with: ["info"]) {
                return Shell.Result(status: 0, stdout: "27.0.0\n", stderr: "")
            }
            if args.starts(with: ["ps", "-a", "-s"]) {
                let row = """
                {"ID":"\(containerID)","Names":"old_worker","Image":"myorg/worker:latest","Status":"Exited (0) 3 days ago","CreatedAt":"2026-10-01T10:00:00Z","Size":"250MB (virtual 600MB)"}
                """
                return Shell.Result(status: 0, stdout: row + "\n", stderr: "")
            }
            return Shell.Result(status: 0, stdout: "", stderr: "")
        }

        let containerScanner = DockerScanner(docker: dockerPath, shell: containerShell)
        let containers = containerScanner.scan(categories: [.dockerContainers])
        XCTAssertEqual(containers.count, 1)

        let item = containers[0]
        XCTAssertEqual(item.category, .dockerContainers)
        XCTAssertEqual(item.safety, .checkFirst)
        XCTAssertFalse(item.canBackUp)
        XCTAssertEqual(item.title, "old_worker")

        let cleaner = makeCleaner(shell: containerShell, docker: dockerPath)
        let deleteReport = cleaner.delete([item])
        XCTAssertEqual(deleteReport.completed, [item.id])
        XCTAssertTrue(deleteReport.failures.isEmpty)

        let rmCalls = containerShell.calls.filter { $0.executable == dockerPath && $0.args.first == "container" }
        XCTAssertEqual(rmCalls.count, 1)
        XCTAssertEqual(rmCalls[0].args, ["container", "rm", containerID])
        XCTAssertFalse(rmCalls[0].args.contains("-f"))
        XCTAssertFalse(rmCalls[0].args.contains("--force"))
    }

    // MARK: 4. Unavailable simulators and editor caches

    func testUnavailableSimulatorsAndEditorCaches() throws {
        let scanner = DeveloperScanner(home: home, includeSystemRuntimes: false)

        // Invalid and empty JSON should safely return empty.
        XCTAssertTrue(scanner.parseUnavailableSimulators(Data()).isEmpty)
        XCTAssertTrue(scanner.parseUnavailableSimulators(Data("not json".utf8)).isEmpty)
        XCTAssertTrue(scanner.parseUnavailableSimulators(Data("{}".utf8)).isEmpty)

        // Create a >= 100 MB mock unavailable simulator device directory.
        let udid = "11111111-2222-3333-4444-555555555555"
        let deviceFile = home + "/Library/Developer/CoreSimulator/Devices/\(udid)/data/big.bin"
        try writeNonZeroFile(at: deviceFile, bytes: 102 * 1024 * 1024)

        let simJSON = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-16-4": [
              { "udid": "\(udid)", "name": "iPhone 14", "isAvailable": false }
            ]
          }
        }
        """
        let simItems = scanner.parseUnavailableSimulators(Data(simJSON.utf8))
        XCTAssertEqual(simItems.count, 1)
        let simItem = simItems[0]
        XCTAssertEqual(simItem.kind, .unavailableSimulators(udids: [udid]))
        XCTAssertGreaterThanOrEqual(simItem.sizeBytes, 100 * 1024 * 1024)

        XCTAssertNotNil(scanner.refusal(for: simItem, xcodeRunning: true))
        XCTAssertNil(scanner.refusal(for: simItem, xcodeRunning: false))

        // Editor cache allow-list & running-process refusal checks.
        let cursorCache = home + "/Library/Application Support/Cursor/Cache"
        let cursorSettings = home + "/Library/Application Support/Cursor/User/settings.json"
        try fm.createDirectory(atPath: cursorCache, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: (cursorSettings as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        XCTAssertTrue(fm.createFile(atPath: cursorSettings, contents: Data("{}".utf8)))

        XCTAssertTrue(scanner.isAllowed(cursorCache))
        XCTAssertFalse(scanner.isAllowed(cursorSettings))

        let cacheItem = CleanupItem(
            id: cursorCache,
            category: .editorCache,
            kind: .files,
            title: "Cursor Cache",
            paths: [cursorCache],
            sizeBytes: 200 * 1024 * 1024,
            lastAccessed: nil,
            lastModified: nil,
            contents: "Cursor cache",
            whySafe: "Rebuilt",
            safety: .safe,
            location: cursorCache
        )
        XCTAssertNotNil(scanner.refusal(for: cacheItem, xcodeRunning: false, editorRunning: { $0 == "Cursor" }))
        XCTAssertNil(scanner.refusal(for: cacheItem, xcodeRunning: false, editorRunning: { _ in false }))

        let settingsItem = CleanupItem(
            id: cursorSettings,
            category: .editorCache,
            kind: .files,
            title: "Cursor settings",
            paths: [cursorSettings],
            sizeBytes: 1024,
            lastAccessed: nil,
            lastModified: nil,
            contents: "Settings",
            whySafe: "N/A",
            safety: .safe,
            location: cursorSettings
        )
        XCTAssertNotNil(scanner.refusal(for: settingsItem, xcodeRunning: false, editorRunning: { _ in false }))
    }

    // MARK: 5. Folder breakdown sorting and system diagnostics

    func testFolderBreakdownAndDiagnostics() throws {
        let breakdownRoot = baseDir + "/breakdown"
        try writeNonZeroFile(at: breakdownRoot + "/small/a.bin", bytes: 16 * 1024)
        try writeNonZeroFile(at: breakdownRoot + "/large/b.bin", bytes: 512 * 1024)
        try writeNonZeroFile(at: breakdownRoot + "/medium/c.bin", bytes: 128 * 1024)

        let children = SystemStorage.folderBreakdown(at: breakdownRoot)
        XCTAssertEqual(children.map(\.name), ["large", "medium", "small"])
        XCTAssertGreaterThan(children[0].sizeBytes, children[1].sizeBytes)
        XCTAssertGreaterThan(children[1].sizeBytes, children[2].sizeBytes)

        let diagShell = MockShell(
            tools: [
                "pgrep": "/usr/bin/pgrep",
                "tar": "/usr/bin/tar",
                "git": "/usr/bin/git",
                "docker": "/usr/local/bin/docker",
            ],
            handler: { _, args in
                if args.starts(with: ["info"]) {
                    return Shell.Result(status: 0, stdout: "27.0.0\n", stderr: "")
                }
                return Shell.Result(status: 0, stdout: "", stderr: "")
            }
        )

        let checks = SystemStorage.runDiagnostics(home: home, shell: diagShell)
        XCTAssertFalse(checks.isEmpty)
        for tool in ["pgrep", "tar", "git", "docker", "colima"] {
            XCTAssertTrue(checks.contains { $0.name == tool }, "Missing diagnostic check for \(tool)")
        }
        XCTAssertTrue(checks.contains { $0.name.hasPrefix("Docker runtime (") && $0.status == .ok })
        XCTAssertTrue(checks.contains { $0.name == "APFS snapshots (tmutil)" })
    }
}
