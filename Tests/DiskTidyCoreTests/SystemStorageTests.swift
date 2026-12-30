import XCTest
@testable import DiskTidyCore

final class SystemStorageTests: XCTestCase {
    var rootDir = ""
    let fm = FileManager.default
    let now = Date()

    override func setUpWithError() throws {
        rootDir = (NSTemporaryDirectory() as NSString).resolvingSymlinksInPath
            + "/dt-sysstorage-" + UUID().uuidString
        try fm.createDirectory(atPath: rootDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: rootDir)
    }

    private func writeNonZeroFile(at path: String, bytes: Int, daysOld: Double) throws {
        let parent = (path as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let data = Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 + 1) })
        fm.createFile(atPath: path, contents: data)
        try setModifiedDate(path, daysOld: daysOld)
    }

    private func setModifiedDate(_ path: String, daysOld: Double) throws {
        let date = now.addingTimeInterval(-daysOld * 86400)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }

    // MARK: - Local APFS snapshots

    func testParseLocalSnapshotsTimeMachineAndUpdates() {
        let output = """
        Snapshots for disk /:
        com.apple.TimeMachine.2026-12-28-143012.local
        com.apple.TimeMachine.2026-12-29-090500
        com.apple.os.update-MSU26A1234
        """

        let snapshots = SystemStorage.parseLocalSnapshots(output)
        XCTAssertEqual(snapshots.count, 3)

        XCTAssertEqual(snapshots[0].name, "com.apple.TimeMachine.2026-12-28-143012.local")
        XCTAssertEqual(snapshots[0].id, "com.apple.TimeMachine.2026-12-28-143012.local")
        XCTAssertFalse(snapshots[0].dateLabel.isEmpty)
        XCTAssertTrue(snapshots[0].dateLabel.contains("28 Dec 2026"))
        XCTAssertTrue(snapshots[0].dateLabel.contains("14:30"))

        XCTAssertEqual(snapshots[1].name, "com.apple.TimeMachine.2026-12-29-090500")
        XCTAssertTrue(snapshots[1].dateLabel.contains("29 Dec 2026"))
        XCTAssertTrue(snapshots[1].dateLabel.contains("09:05"))

        XCTAssertEqual(snapshots[2].name, "com.apple.os.update-MSU26A1234")
        XCTAssertEqual(snapshots[2].dateLabel, "macOS update")
    }

    func testParseLocalSnapshotsEmptyAndNoSnapshotsOutput() {
        XCTAssertEqual(SystemStorage.parseLocalSnapshots(""), [])
        XCTAssertEqual(SystemStorage.parseLocalSnapshots("Snapshots for disk /:\n\n"), [])
        XCTAssertEqual(SystemStorage.parseLocalSnapshots("No local snapshots found\n"), [])
    }

    func testDiskSpaceInfoPurgeableCalculation() {
        let info = DiskSpaceInfo(
            totalBytes: 500_000_000_000,
            strictFreeBytes: 40_000_000_000,
            importantAvailableBytes: 75_000_000_000,
            localSnapshots: []
        )
        XCTAssertEqual(info.purgeableBytes, 35_000_000_000)

        let clamped = DiskSpaceInfo(
            totalBytes: 500_000_000_000,
            strictFreeBytes: 50_000_000_000,
            importantAvailableBytes: 40_000_000_000,
            localSnapshots: []
        )
        XCTAssertEqual(clamped.purgeableBytes, 0)
    }

    // MARK: - Colima profiles & df parsing

    func testParseColimaProfilesNDJSON() {
        let ndjson = """
        {"name":"default","status":"Running","arch":"aarch64","cpus":4,"memory":8589934592,"disk":64424509440,"runtime":"docker"}
        {"name":"work","status":"Stopped","arch":"aarch64","cpus":2,"memory":4294967296,"disk":32212254720,"runtime":"docker"}
        invalid-json-line

        {"name":"staging","status":"running","runtime":"containerd"}
        """

        let profiles = SystemStorage.parseColimaProfiles(ndjson)
        XCTAssertEqual(profiles.count, 3)
        XCTAssertEqual(profiles[0].name, "default")
        XCTAssertTrue(profiles[0].running)
        XCTAssertEqual(profiles[1].name, "work")
        XCTAssertFalse(profiles[1].running)
        XCTAssertEqual(profiles[2].name, "staging")
        XCTAssertTrue(profiles[2].running)
    }

    func testParseDFUsedBytesBusyBoxAndGNU() {
        let busyBoxDF = """
        Filesystem           1K-blocks      Used Available Use% Mounted on
        /dev/vda1             60969092   8341928  49494128  14% /
        """
        XCTAssertEqual(SystemStorage.parseDFUsedBytes(busyBoxDF), 8_341_928 * 1024)

        let posixDF = """
        Filesystem   1024-blocks      Used Available Capacity  iused      ifree %iused  Mounted on
        /dev/disk3s1   971350180 658958844 295479100    70%  4795865 2954791000    0%   /
        """
        XCTAssertEqual(SystemStorage.parseDFUsedBytes(posixDF), 658_958_844 * 1024)

        let gnuDF = """
        Filesystem       1B-blocks       Used  Available Use% Mounted on
        /dev/vda1      62432350208 8542134272 50681987072  15% /
        """
        XCTAssertEqual(SystemStorage.parseDFUsedBytes(gnuDF), 8_542_134_272)

        let wrappedDF = """
        Filesystem           1K-blocks      Used Available Use% Mounted on
        /dev/mapper/ubuntu--vg-ubuntu--lv
                              60969092   4194304  53641752   7% /
        """
        XCTAssertEqual(SystemStorage.parseDFUsedBytes(wrappedDF), 4_194_304 * 1024)

        XCTAssertNil(SystemStorage.parseDFUsedBytes(""))
        XCTAssertNil(SystemStorage.parseDFUsedBytes("Filesystem Size Used Avail Use% Mounted on\n/dev/vda1 60G 8G 50G 14% /"))
    }

    func testColimaProfileStatusReclaimableBytes() {
        let running = ColimaProfileStatus(
            name: "default",
            running: true,
            hostDiskBytes: 25_000_000_000,
            guestUsedBytes: 9_000_000_000
        )
        XCTAssertEqual(running.reclaimableBytes, 16_000_000_000)

        let runningNoShrink = ColimaProfileStatus(
            name: "tight",
            running: true,
            hostDiskBytes: 5_000_000_000,
            guestUsedBytes: 6_000_000_000
        )
        XCTAssertEqual(runningNoShrink.reclaimableBytes, 0)

        let runningMissingGuest = ColimaProfileStatus(
            name: "noguest",
            running: true,
            hostDiskBytes: 20_000_000_000,
            guestUsedBytes: nil
        )
        XCTAssertEqual(runningMissingGuest.reclaimableBytes, 0)

        let stopped = ColimaProfileStatus(
            name: "work",
            running: false,
            hostDiskBytes: 25_000_000_000,
            guestUsedBytes: 9_000_000_000
        )
        XCTAssertEqual(stopped.reclaimableBytes, 0)
    }

    // MARK: - Container runtime detection

    func testContainerRuntimeDetection() throws {
        let appsDir = rootDir + "/Applications"
        try fm.createDirectory(atPath: appsDir, withIntermediateDirectories: true)

        let emptyHome = rootDir + "/empty-home"
        try fm.createDirectory(atPath: emptyHome, withIntermediateDirectories: true)

        XCTAssertEqual(
            ContainerRuntime.detect(home: emptyHome, docker: nil, colima: nil, podman: nil, applicationsDir: appsDir),
            .none
        )
        XCTAssertEqual(
            ContainerRuntime.detect(home: emptyHome, docker: "/usr/local/bin/docker", colima: nil, podman: nil, applicationsDir: appsDir),
            .docker
        )
        XCTAssertEqual(
            ContainerRuntime.detect(home: emptyHome, docker: nil, colima: nil, podman: "/opt/homebrew/bin/podman", applicationsDir: appsDir),
            .podman
        )

        let dockerApp = appsDir + "/Docker.app"
        try fm.createDirectory(atPath: dockerApp, withIntermediateDirectories: true)
        XCTAssertEqual(
            ContainerRuntime.detect(home: emptyHome, docker: "/usr/local/bin/docker", colima: nil, podman: "/opt/homebrew/bin/podman", applicationsDir: appsDir),
            .dockerDesktop
        )

        let orbHome = rootDir + "/orb-home"
        try fm.createDirectory(atPath: orbHome + "/.orbstack", withIntermediateDirectories: true)
        XCTAssertEqual(
            ContainerRuntime.detect(home: orbHome, docker: "/usr/local/bin/docker", colima: nil, podman: nil, applicationsDir: appsDir),
            .orbStack
        )

        let orbApp = appsDir + "/OrbStack.app"
        try fm.createDirectory(atPath: orbApp, withIntermediateDirectories: true)
        XCTAssertEqual(
            ContainerRuntime.detect(home: emptyHome, docker: "/usr/local/bin/docker", colima: nil, podman: nil, applicationsDir: appsDir),
            .orbStack
        )

        let colimaHome = rootDir + "/colima-home"
        try fm.createDirectory(atPath: colimaHome + "/.colima", withIntermediateDirectories: true)
        XCTAssertEqual(
            ContainerRuntime.detect(home: colimaHome, docker: "/usr/local/bin/docker", colima: nil),
            .colima
        )
        XCTAssertEqual(
            ContainerRuntime.detect(home: emptyHome, docker: nil, colima: "/opt/homebrew/bin/colima"),
            .colima
        )

        for runtime in [ContainerRuntime.colima, .orbStack, .dockerDesktop, .podman, .docker, .none] {
            XCTAssertFalse(runtime.startHint.isEmpty)
            XCTAssertFalse(runtime.startHint.contains("—"))
        }
    }

    // MARK: - Dormant build artifacts

    func testScanDormantArtifactsFiltersAgeAndSize() throws {
        let codeRoot = rootDir + "/Code"
        try fm.createDirectory(atPath: codeRoot, withIntermediateDirectories: true)

        // Dormant repo (> 60 days old, large enough)
        let dormantRepo = codeRoot + "/legacy-app"
        let dormantModules = dormantRepo + "/node_modules"
        try writeNonZeroFile(at: dormantModules + "/pkg/index.bin", bytes: 32_768, daysOld: 90)
        try writeNonZeroFile(at: dormantRepo + "/.git/HEAD", bytes: 24, daysOld: 90)
        try setModifiedDate(dormantModules + "/pkg", daysOld: 90)
        try setModifiedDate(dormantModules, daysOld: 90)
        try setModifiedDate(dormantRepo, daysOld: 90)

        // Second dormant repo with a larger .venv folder to check largest-first sorting
        let dormantPython = codeRoot + "/ml-archive"
        let dormantVenv = dormantPython + "/.venv"
        try writeNonZeroFile(at: dormantVenv + "/lib/weights.bin", bytes: 65_536, daysOld: 120)
        try setModifiedDate(dormantVenv + "/lib", daysOld: 120)
        try setModifiedDate(dormantVenv, daysOld: 120)
        try setModifiedDate(dormantPython, daysOld: 120)

        // Recent repo (< 60 days old) must not be reported
        let recentRepo = codeRoot + "/active-app"
        let recentModules = recentRepo + "/node_modules"
        try writeNonZeroFile(at: recentModules + "/pkg/index.bin", bytes: 32_768, daysOld: 5)
        try setModifiedDate(recentModules + "/pkg", daysOld: 5)
        try setModifiedDate(recentModules, daysOld: 5)
        try setModifiedDate(recentRepo, daysOld: 5)

        // Old artifact inside a repo whose .git/HEAD was recently updated must not be reported
        let activeGitRepo = codeRoot + "/rechecked-app"
        let oldTarget = activeGitRepo + "/target"
        try writeNonZeroFile(at: oldTarget + "/debug/app.bin", bytes: 32_768, daysOld: 100)
        try setModifiedDate(oldTarget + "/debug", daysOld: 100)
        try setModifiedDate(oldTarget, daysOld: 100)
        try writeNonZeroFile(at: activeGitRepo + "/.git/HEAD", bytes: 24, daysOld: 2)

        // Old artifact smaller than minBytes must not be reported
        let tinyRepo = codeRoot + "/tiny-old"
        let tinyNext = tinyRepo + "/.next"
        try writeNonZeroFile(at: tinyNext + "/cache.bin", bytes: 512, daysOld: 100)
        try setModifiedDate(tinyNext, daysOld: 100)
        try setModifiedDate(tinyRepo, daysOld: 100)

        let artifacts = SystemStorage.scanDormantArtifacts(
            codeRoots: [codeRoot],
            minAgeDays: 60,
            minBytes: 16_384,
            now: now
        )

        XCTAssertEqual(artifacts.count, 2)
        XCTAssertEqual(artifacts[0].project, "ml-archive")
        XCTAssertEqual(artifacts[0].kind, ".venv")
        XCTAssertEqual(artifacts[0].path, dormantVenv)
        XCTAssertGreaterThanOrEqual(artifacts[0].sizeBytes, artifacts[1].sizeBytes)

        XCTAssertEqual(artifacts[1].project, "legacy-app")
        XCTAssertEqual(artifacts[1].kind, "node_modules")
        XCTAssertEqual(artifacts[1].path, dormantModules)

        // Report-only type check: DormantArtifact is distinct from CleanupItem
        XCTAssertFalse((artifacts as Any) is [CleanupItem])
    }
}
