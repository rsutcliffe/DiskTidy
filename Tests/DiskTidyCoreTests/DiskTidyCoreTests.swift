import XCTest
@testable import DiskTidyCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class DiskTidyCoreTests: XCTestCase {
    var home = ""
    var dest = ""
    let fm = FileManager.default
    let now = Date()

    override func setUpWithError() throws {
        let base = NSTemporaryDirectory() + "disktidy-" + UUID().uuidString
        home = base + "/home"; dest = base + "/ssd"
        try fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
        try buildMockHome()
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: (home as NSString).deletingLastPathComponent)
    }

    func write(_ rel: String, bytes: Int = 1000, text: String? = nil, daysOld: Double = 0) throws {
        let p = home + "/" + rel
        try fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let data = text.map { Data($0.utf8) } ?? Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        fm.createFile(atPath: p, contents: data)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-daysOld * 86400)], ofItemAtPath: p)
    }

    func restorer(docker: String? = nil) -> Restorer {
        let r = Restorer(home: home, docker: docker)
        r.claudeDesktopRunning = { false }; r.claudeCodeRunning = { false }
        return r
    }

    func transcript(cwd: String, prompt: String) -> String {
        """
        {"type":"summary","cwd":"\(cwd)"}
        {"type":"user","cwd":"\(cwd)","message":{"role":"user","content":"\(prompt)"}}
        {"type":"assistant","message":{"content":[{"type":"text","text":"ok"}]}}
        """
    }

    func buildMockHome() throws {
        let b = "Library/Application Support/Claude/vm_bundles/claudevm.bundle/"
        try write(b + "rootfs.img", bytes: 300_000)
        try write(b + "initrd", bytes: 20_000)
        for f in ["sessiondata.img", "gvisorMacAddress", "machineIdentifier", "efivars.fd", "vmIP"] {
            try write(b + f, bytes: 5_000)
        }
        try write("Library/Application Support/Claude/Cache/data_1", bytes: 50_000)
        try write("Library/Application Support/Claude/claude_desktop_config.json", text: "{}")
        try write("Library/Logs/Claude/main.log", bytes: 2_000)
        try fm.createDirectory(atPath: home + "/Code/Live", withIntermediateDirectories: true)

        // Live project: ages 100, 90, 30, 20, 1 days
        for (i, age) in [100.0, 90, 30, 20, 1].enumerated() {
            try write(".claude/projects/Live/l\(i + 1).jsonl", text: transcript(cwd: home + "/Code/Live", prompt: "Live task \(i + 1)"), daysOld: age)
        }
        // Gone project: ages 50, 40, 30, 20, 10
        for (i, age) in [50.0, 40, 30, 20, 10].enumerated() {
            try write(".claude/projects/Gone/g\(i + 1).jsonl", text: transcript(cwd: home + "/Code/Gone/.claude/worktrees/old-branch", prompt: "Gone task \(i + 1)"), daysOld: age)
        }
        try write(".claude/projects/Gone/g1/tool-results/out.txt", bytes: 3_000)
        try write(".claude/file-history/g1/snap", bytes: 1_000)
        try write(".claude/projects/Live/memory/MEMORY.md", text: "remember", daysOld: 200)
        try write(".claude/settings.json", text: "{}")
        try write(".claude/debug/old.txt", bytes: 1_000, daysOld: 30)
        try write(".claude/debug/new.txt", bytes: 1_000, daysOld: 1)
    }

    /// The mock home's Claude folders must not be judged by what is running on this Mac.
    func cleaner() -> Cleaner {
        let c = Cleaner(home: home, docker: nil, colima: nil)
        c.claudeDesktopRunning = { false }; c.claudeCodeRunning = { false }
        return c
    }

    func scan() -> [CleanupItem] { ClaudeScanner(home: home, now: now).scan().items }

    // MARK: Scanner

    func testTranscriptRules() {
        let ids = Set(scan().filter { $0.category == .codeTranscripts }.map { ($0.id as NSString).lastPathComponent })
        XCTAssertEqual(ids, ["l1.jsonl", "l2.jsonl", "g1.jsonl", "g2.jsonl"],
                       "Live keeps newest 3 and anything under 60 days; Gone keeps newest 3 only")
    }

    func testTranscriptSummaryAndLinkedFolders() throws {
        let g1 = try XCTUnwrap(scan().first { $0.id.hasSuffix("g1.jsonl") })
        XCTAssertEqual(g1.title, "Gone › old-branch")
        XCTAssertTrue(g1.contents.contains("Gone task 1"))
        XCTAssertEqual(g1.paths.count, 3, "transcript + session folder + file history")
        XCTAssertEqual(g1.safety, .backupFirst)
    }

    func testProtectedSummary() {
        let p = ClaudeScanner(home: home, now: now).scan().protected
        XCTAssertEqual(p.reduce(0) { $0 + $1.count }, 6)
    }

    func testVMIdentityFilesNeverOffered() {
        let names = scan().filter { $0.category == .vmImage }.map(\.title)
        XCTAssertEqual(Set(names), ["rootfs.img", "initrd"])
        let session = scan().filter { $0.category == .sessionData }
        XCTAssertEqual(session.map(\.title), ["sessiondata.img"])
        XCTAssertEqual(session.first?.safety, .moveOnly)
    }

    func testOrdinaryCategoriesAndProtectedFilesAbsent() {
        let all = scan()
        XCTAssertTrue(all.contains { $0.category == .appCache && $0.title == "Cache" })
        XCTAssertTrue(all.contains { $0.category == .appLogs })
        let debug = all.first { $0.category == .codeDebug }
        XCTAssertEqual(debug?.paths.count, 1, "only the 30-day-old debug log")
        let every = all.flatMap(\.paths)
        XCTAssertFalse(every.contains { $0.contains("/memory") || $0.hasSuffix("settings.json") || $0.hasSuffix("claude_desktop_config.json") })
    }

    func testSizesAreRealOnDiskSizes() throws {
        let rootfs = try XCTUnwrap(scan().first { $0.title == "rootfs.img" })
        XCTAssertGreaterThanOrEqual(rootfs.sizeBytes, 300_000)
        XCTAssertNotNil(rootfs.lastAccessed)
    }


    func testAccessDatesIgnoreFoldersAndOwnReads() throws {
        // Give files an old access date, then scan twice: the scan's own reads must not make them look recent.
        let old = now.addingTimeInterval(-40 * 86400)
        let t = home + "/.claude/projects/Gone/g1.jsonl"
        let cache = home + "/Library/Application Support/Claude/Cache/data_1"
        let linked = [home + "/.claude/projects/Gone/g1/tool-results/out.txt", home + "/.claude/file-history/g1/snap"]
        for p in [t, cache] + linked {
            var times = [timespec(tv_sec: Int(old.timeIntervalSince1970), tv_nsec: 0),
                         timespec(tv_sec: Int(old.timeIntervalSince1970), tv_nsec: 0)]
            XCTAssertEqual(utimensat(AT_FDCWD, p, &times, 0), 0)
        }
        let first = scan()
        let g1 = try XCTUnwrap(first.first { $0.id == t })
        XCTAssertEqual(g1.lastAccessed?.timeIntervalSince1970 ?? 0, old.timeIntervalSince1970, accuracy: 2)
        let c = try XCTUnwrap(first.first { $0.title == "Cache" })
        XCTAssertEqual(c.lastAccessed?.timeIntervalSince1970 ?? 0, old.timeIntervalSince1970, accuracy: 2,
                       "folder's own access time must not count")
    }

    func testNothingChangedInLast24HoursIsOffered() throws {
        let rules: TranscriptRules = { var r = TranscriptRules(); r.keepNewest = 0; r.minAgeDays = 0; r.liveProjectDays = 0; return r }()
        try write(".claude/projects/Gone/fresh.jsonl", text: transcript(cwd: "/nowhere", prompt: "live now"), daysOld: 0.1)
        let ids = ClaudeScanner(home: home, rules: rules, now: now).scan().items.map(\.id)
        XCTAssertFalse(ids.contains { $0.hasSuffix("fresh.jsonl") })
    }

    func testFolderContainingProtectedFileIsRefused() throws {
        try write("Library/Application Support/Claude/Cache/memory/MEMORY.md", text: "keep")
        let cache = try XCTUnwrap(scan().first { $0.title == "Cache" })
        let c = cleaner(); c.allowSameDisk = true
        XCTAssertTrue(c.delete([cache]).completed.isEmpty)
        XCTAssertTrue(try c.moveToBackup([cache], destination: dest).completed.isEmpty)
        XCTAssertTrue(FileStats.exists(cache.paths[0]))
    }

    // MARK: Actions

    func testDeleteRefusesMoveOnly() throws {
        let session = try XCTUnwrap(scan().first { $0.category == .sessionData })
        let r = cleaner().delete([session])
        XCTAssertTrue(r.completed.isEmpty)
        XCTAssertTrue(FileStats.exists(session.paths[0]))
    }

    func testDeleteRemovesOnlyItemPaths() throws {
        let cache = try XCTUnwrap(scan().first { $0.category == .appCache })
        let r = cleaner().delete([cache])
        XCTAssertEqual(r.completed, [cache.id])
        XCTAssertFalse(FileStats.exists(cache.paths[0]))
        XCTAssertTrue(FileStats.exists(home + "/Library/Application Support/Claude/claude_desktop_config.json"))
    }

    func testMoveToBackupCopiesVerifiesThenRemoves() throws {
        let items = scan().filter { [.codeTranscripts, .sessionData, .vmImage].contains($0.category) }
        let c = cleaner(); c.allowSameDisk = true
        let r = try c.moveToBackup(items, destination: dest)
        XCTAssertTrue(r.failures.isEmpty, "\(r.failures)")
        XCTAssertEqual(r.completed.count, items.count)
        let run = try XCTUnwrap(r.backupFolder)
        for item in items {
            for p in item.paths {
                XCTAssertFalse(FileStats.exists(p), "original removed: \(p)")
                XCTAssertTrue(FileStats.exists(run + "/files" + p), "backup present: \(p)")
            }
        }
        XCTAssertTrue(FileStats.exists(run + "/RESTORE.txt"))
        XCTAssertTrue(FileStats.exists(home + "/.claude/projects/Live/memory/MEMORY.md"))
        XCTAssertTrue(FileStats.exists(home + "/Library/Application Support/Claude/vm_bundles/claudevm.bundle/gvisorMacAddress"))
    }

    // MARK: Restore

    func testRestoreReturnsEverythingAndNeverOverwrites() throws {
        let items = scan().filter { [.codeTranscripts, .sessionData, .vmImage].contains($0.category) }
        let paths = items.flatMap(\.paths)
        var before: [String: Data] = [:]
        for p in paths where !FileStats.isDirectory(p) { before[p] = fm.contents(atPath: p) }
        let c = cleaner(); c.allowSameDisk = true
        let run = try XCTUnwrap(try c.moveToBackup(items, destination: dest).backupFolder)
        paths.forEach { XCTAssertFalse(FileStats.exists($0)) }

        let sets = Restorer.findBackups(in: dest)
        XCTAssertEqual(sets.map(\.folder), [run])
        let r = try restorer().restore(sets[0])
        XCTAssertTrue(r.failures.isEmpty, "\(r.failures)")
        XCTAssertTrue(r.skipped.isEmpty)
        XCTAssertEqual(r.restored.count, paths.count)
        for (p, data) in before { XCTAssertEqual(fm.contents(atPath: p), data, "restored byte for byte: \(p)") }
        XCTAssertTrue(FileStats.exists(run + "/files" + paths[0]), "backup kept")

        // A second restore changes nothing, even where the file has since been edited.
        let edited = try XCTUnwrap(before.keys.first)
        try Data("newer".utf8).write(to: URL(fileURLWithPath: edited))
        let again = try restorer().restore(sets[0])
        XCTAssertTrue(again.restored.isEmpty)
        XCTAssertEqual(again.skipped.count, paths.count)
        XCTAssertEqual(fm.contents(atPath: edited), Data("newer".utf8))
    }

    func testRestoreRefusesPathsOutsideHome() throws {
        let base = (home as NSString).deletingLastPathComponent
        let run = dest + "/DiskTidyBackup/20261016_000000"
        let outside = base + "/outside.txt"
        try fm.createDirectory(atPath: run + "/files" + base, withIntermediateDirectories: true)
        fm.createFile(atPath: run + "/files" + outside, contents: Data("x".utf8))
        try "Disk Tidy backup\n\n\(outside)\n\(home)/../escape.txt\n".write(toFile: run + "/MANIFEST.txt", atomically: true, encoding: .utf8)
        let set = try XCTUnwrap(Restorer.findBackups(in: dest).first)
        let r = try restorer().restore(set)
        XCTAssertTrue(r.restored.isEmpty)
        XCTAssertEqual(r.failures.count, 2)
        XCTAssertFalse(FileStats.exists(outside))
    }

    func testManifestParsesDockerEntries() throws {
        let run = dest + "/DiskTidyBackup/20261016_010203"
        try fm.createDirectory(atPath: run, withIntermediateDirectories: true)
        try """
        Disk Tidy backup 16 Oct 2026

        \(home)/a.txt
        docker image ghcr.io/x/y:1 -> \(run)/docker-images/ghcr.io_x_y_1.tar
        docker volume supabase_db_x -> \(run)/docker-volumes/supabase_db_x.tgz
        """.write(toFile: run + "/MANIFEST.txt", atomically: true, encoding: .utf8)
        let s = try XCTUnwrap(Restorer.findBackups(in: dest + "/DiskTidyBackup").first)
        XCTAssertEqual(s.files, [home + "/a.txt"])
        XCTAssertEqual(s.dockerImages.first?.title, "ghcr.io/x/y:1")
        XCTAssertEqual(s.dockerVolumes.first?.file, run + "/docker-volumes/supabase_db_x.tgz")
        XCTAssertNotNil(s.date)
        XCTAssertEqual(s.itemCount, 3)
    }

    func testMoveRefusesSameDisk() throws {
        let items = scan().filter { $0.category == .appCache }
        XCTAssertThrowsError(try cleaner().moveToBackup(items, destination: dest))
        XCTAssertTrue(FileStats.exists(items[0].paths[0]))
    }

    func testCompareDetectsCorruption() throws {
        try write("a.bin", bytes: 10_000); try write("b.bin", bytes: 10_000)
        XCTAssertNoThrow(try Cleaner.compareFiles(home + "/a.bin", home + "/b.bin"))
        let h = try XCTUnwrap(FileHandle(forWritingAtPath: home + "/b.bin"))
        h.seek(toFileOffset: 5_000); h.write(Data([0xFF])); try h.close()
        XCTAssertThrowsError(try Cleaner.compareFiles(home + "/a.bin", home + "/b.bin"))
    }

    // MARK: Docker parsing

    func testDockerParsing() {
        XCTAssertEqual(Format.dockerSize("1.26GB"), 1_260_000_000)
        XCTAssertEqual(Format.dockerSize("89.3kB"), 89_300)
        XCTAssertTrue(DockerScanner.isAnonymous(String(repeating: "a1", count: 32)))
        XCTAssertFalse(DockerScanner.isAnonymous("supabase_db_exampleapp"))
        let df = """
        Local Volumes space usage:

        VOLUME NAME                 LINKS     SIZE
        supabase_db_exampleapp      1         412.5MB
        \(String(repeating: "ab", count: 32))   0   1.2GB

        Build cache usage: 0B
        """
        let s = DockerScanner.parseVolumeSizes(df)
        XCTAssertEqual(s["supabase_db_exampleapp"], 412_500_000)
        XCTAssertEqual(s[String(repeating: "ab", count: 32)], 1_200_000_000)
        XCTAssertTrue(DockerScanner.describeImage("ghcr.io/supabase/storage-api").contains("storage"))
        XCTAssertNotNil(DockerScanner.parseDockerDate("2026-09-03 10:15:22 +0100 BST"))
    }

    // MARK: Worktree report

    @discardableResult
    func git(_ path: String, _ args: String...) throws -> String {
        let exe = try XCTUnwrap(Shell.find("git"), "git not installed")
        let r = Shell.run(exe, ["-C", path, "-c", "user.email=t@example.com", "-c", "user.name=t"] + args)
        XCTAssertTrue(r.ok, "git \(args) failed: \(r.stderr)")
        return r.stdout
    }

    func testWorktreeReportIsReadOnlyAndFlagsUnsavedWork() throws {
        let gone = home + "/Code/Gone/.claude/worktrees/"
        let remote = (home as NSString).deletingLastPathComponent + "/remote.git"
        try fm.createDirectory(atPath: remote, withIntermediateDirectories: true)
        try git(remote, "init", "--bare")

        // Unsaved: no remote, one untracked file.
        let unsaved = gone + "old-branch"
        try fm.createDirectory(atPath: unsaved, withIntermediateDirectories: true)
        try git(unsaved, "init")
        try write("Code/Gone/.claude/worktrees/old-branch/a.txt", text: "a")
        try git(unsaved, "add", "."); try git(unsaved, "commit", "-m", "one")
        try write("Code/Gone/.claude/worktrees/old-branch/b.txt", text: "b")

        // Clean: committed and pushed.
        let pushed = gone + "pushed-branch"
        try fm.createDirectory(atPath: pushed, withIntermediateDirectories: true)
        try git(pushed, "init")
        try write("Code/Gone/.claude/worktrees/pushed-branch/a.txt", text: "a")
        try git(pushed, "add", "."); try git(pushed, "commit", "-m", "one")
        try git(pushed, "remote", "add", "origin", remote)
        try git(pushed, "push", "-u", "origin", "HEAD")

        // A repository with no Claude Code transcript is still found because it is in ~/Code.
        try write("Code/NoTranscript/.claude/worktrees/loose/a.txt", text: "a")

        let before = try git(unsaved, "status", "--porcelain")
        let reports = ClaudeScanner(home: home, now: now).scanWorktrees()
        XCTAssertEqual(Set(reports.map(\.name)), ["old-branch", "pushed-branch", "loose"])
        let u = try XCTUnwrap(reports.first { $0.name == "old-branch" })
        XCTAssertEqual(u.state, .unsaved)
        XCTAssertEqual(u.uncommitted, 1)
        XCTAssertFalse(u.hasRemote)
        XCTAssertEqual(u.project, "Gone")
        XCTAssertGreaterThan(u.sizeBytes, 0)
        let p = try XCTUnwrap(reports.first { $0.name == "pushed-branch" })
        XCTAssertEqual(p.state, .clean)
        XCTAssertEqual(p.unpushed, 0)

        // Reporting changes nothing and never reaches the cleanup list.
        XCTAssertEqual(try git(unsaved, "status", "--porcelain"), before)
        XCTAssertTrue(scan().allSatisfy { item in item.paths.allSatisfy { !$0.contains("/worktrees/") } })
    }

    // MARK: Review fixes

    func testAppOpenedAfterTheScanStillBlocks() throws {
        let items = scan()
        let cache = try XCTUnwrap(items.first { $0.category == .appCache })
        let session = try XCTUnwrap(items.first { $0.category == .sessionData })
        let debug = try XCTUnwrap(items.first { $0.category == .codeDebug })
        let c = cleaner(); c.allowSameDisk = true
        c.claudeDesktopRunning = { true }; c.claudeCodeRunning = { true }
        XCTAssertTrue(c.delete([cache, debug]).completed.isEmpty)
        XCTAssertTrue(try c.moveToBackup([session], destination: dest).completed.isEmpty)
        XCTAssertTrue((cache.paths + debug.paths + session.paths).allSatisfy(FileStats.exists))
    }

    func testOnlySessionDataSkipsProtectionWhenMoved() throws {
        try write("ClaudeVMBackup/memory/note.md", text: "keep")
        let item = try XCTUnwrap(scan().first { $0.title == "ClaudeVMBackup" })
        let c = cleaner(); c.allowSameDisk = true
        XCTAssertTrue(try c.moveToBackup([item], destination: dest).completed.isEmpty)
        XCTAssertTrue(FileStats.exists(home + "/ClaudeVMBackup/memory/note.md"))
    }

    func testCompareDetectsRetargetedLink() throws {
        for (dir, target) in [("one", "a"), ("two", "b")] {
            try fm.createDirectory(atPath: dest + "/" + dir, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: dest + "/" + dir + "/l", withDestinationPath: target)
        }
        XCTAssertThrowsError(try Cleaner.compareTrees(dest + "/one", dest + "/two"))
        XCTAssertThrowsError(try Cleaner.compareTrees(dest + "/one/l", dest + "/two/l"))
        XCTAssertNoThrow(try Cleaner.compareTrees(dest + "/one", dest + "/one"))
    }

    func testCommandTimesOut() {
        let started = Date()
        // The backgrounded child keeps the pipes open after the shell is stopped.
        let r = Shell.run("/bin/sh", ["-c", "echo part; sleep 20 & wait"], timeout: 1)
        XCTAssertTrue(r.timedOut)
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.stdout, "")
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        XCTAssertEqual(Shell.run("/bin/echo", ["hi"]).stdout, "hi\n")
    }

    func testRulesSurviveRestart() throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: "disktidy-test"))
        defer { store.removePersistentDomain(forName: "disktidy-test") }
        store.removePersistentDomain(forName: "disktidy-test")
        XCTAssertEqual(TranscriptRules.load(from: store), TranscriptRules())
        var rules = TranscriptRules(); rules.keepNewest = 7; rules.minAgeDays = 0
        rules.save(to: store)
        XCTAssertEqual(TranscriptRules.load(from: store), rules)
    }

    func testFinishedCommandDoesNotWaitForItsChild() {
        let started = Date()
        let r = Shell.run("/bin/sh", ["-c", "sleep 20 & echo hi"], timeout: Shell.longTimeout)
        XCTAssertEqual(r.stdout, "hi\n")
        XCTAssertTrue(r.ok)
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
    }

    func testRestoreRefusesRunningAppsAndLinksOutOfHome() throws {
        try write("Code/Live/out/note.txt", text: "x")
        let outside = (home as NSString).deletingLastPathComponent + "/outside"
        let run = dest + "/DiskTidyBackup/20260101_000000"
        let paths = [home + "/.claude/x.txt", home + "/door/y.txt"]
        for p in paths {
            try fm.createDirectory(atPath: (run + "/files" + p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: run + "/files" + p, contents: Data("x".utf8))
        }
        try fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: home + "/door", withDestinationPath: outside)
        try paths.joined(separator: "\n").write(toFile: run + "/MANIFEST.txt", atomically: true, encoding: .utf8)
        let set = try XCTUnwrap(Restorer.findBackups(in: dest).first)
        let r = restorer(); r.claudeCodeRunning = { true }
        let report = try r.restore(set)
        XCTAssertEqual(report.restored, [])
        XCTAssertEqual(report.failures.count, 2)
        XCTAssertFalse(fm.fileExists(atPath: outside + "/y.txt"))
        XCTAssertEqual(set.selecting([paths[0]]).files, [paths[0]])
    }

    func testCancelledMoveLeavesTheOriginalAndNoPartialCopy() throws {
        let cache = try XCTUnwrap(scan().first { $0.category == .appCache })
        let c = cleaner(); c.allowSameDisk = true
        var seen: [Int64] = []
        var cancel = false
        c.progress = { done, total in seen.append(done); XCTAssertLessThanOrEqual(done, total); cancel = true }
        c.isCancelled = { cancel }
        let r = try c.moveToBackup([cache], destination: dest)
        XCTAssertTrue(r.completed.isEmpty)
        XCTAssertTrue(cache.paths.allSatisfy(FileStats.exists))
        let copy = try XCTUnwrap(r.backupFolder) + "/files" + cache.paths[0]
        XCTAssertFalse(fm.fileExists(atPath: copy))
        XCTAssertFalse(seen.isEmpty)
    }

    func testPathWithLineBreakIsNotMoved() throws {
        try write("Library/Logs/Claude/odd\nname.log", bytes: 10)
        let logs = try XCTUnwrap(scan().first { $0.category == .appLogs })
        let c = cleaner(); c.allowSameDisk = true
        XCTAssertTrue(try c.moveToBackup([logs], destination: dest).completed.isEmpty)
        XCTAssertTrue(logs.paths.allSatisfy(FileStats.exists))
    }

    /// A stand-in `docker` that answers from a script and records what it was asked.
    func fakeDocker() throws -> (path: String, calls: () -> String) {
        let base = (home as NSString).deletingLastPathComponent
        let script = base + "/docker", log = base + "/docker.log"
        try """
        #!/bin/sh
        echo "$@" >> "\(log)"
        case "$1 $2" in
        "info --format") echo 1 ;;
        "system df") if [ "$3" = "-v" ]; then
            printf 'Images space usage:\\n\\nREPOSITORY TAG IMAGE ID CREATED SIZE SHARED SIZE UNIQUE SIZE CONTAINERS\\n'
            printf 'node 24 aaaaaaaaaaaa 3 weeks ago 352MB 300MB 52MB 0\\n'
          else echo '{"Type":"Build Cache","Reclaimable":"2GB"}'; fi ;;
        "ps -aq") ;;
        "image ls") case "$*" in
            *json*) echo '{"ID":"sha256:aaaaaaaaaaaabbbb","Repository":"node","Tag":"24","Size":"352MB"}' ;;
            *) echo node:24 ;; esac ;;
        "image inspect") exit 1 ;;
        "volume ls") ;;
        esac
        """.write(toFile: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        return (script, { (try? String(contentsOfFile: log, encoding: .utf8)) ?? "" })
    }

    func testDockerSizesBuildCacheAndHelperImage() throws {
        let docker = try fakeDocker()
        let items = DockerScanner(docker: docker.path).scan()
        XCTAssertEqual(items.first { $0.category == .dockerImages }?.sizeBytes, 52_000_000)
        let cache = try XCTUnwrap(items.first { $0.category == .dockerBuildCache })
        XCTAssertEqual(cache.sizeBytes, 2_000_000_000)
        XCTAssertFalse(cache.canBackUp)
        XCTAssertEqual(DockerScanner.tarImage(docker.path), "node:24")
        let c = Cleaner(home: home, docker: docker.path, colima: nil)
        XCTAssertEqual(c.delete([cache]).completed, ["buildcache"])
        XCTAssertTrue(docker.calls().contains("builder prune --all --force"))
        XCTAssertEqual(Cleaner.runningProfiles("{\"name\":\"a\",\"status\":\"Running\"}\n{\"name\":\"b\",\"status\":\"Stopped\"}"), ["a"])
    }

    func testInstallBlocksPackageCachesOnly() {
        let pattern = try! NSRegularExpression(pattern: Shell.installPattern)
        func matches(_ s: String) -> Bool { pattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        for line in ["npm install", "node /x/pnpm.cjs install", "/opt/homebrew/bin/uv sync", "pip install requests",
                     "ruby /opt/homebrew/Library/Homebrew/brew.rb upgrade", "/runner/bin/Runner.Worker spawnclient", "yarn"] {
            XCTAssertTrue(matches(line), line)
        }
        for line in ["npm exec some-mcp-server", "node server.js", "pnpm run dev", "/usr/bin/uvicorn app"] {
            XCTAssertFalse(matches(line), line)
        }
        let dev = DeveloperScanner(home: "/tmp/nobody")
        let cache = CleanupItem(id: "c", category: .packageCache, title: "npm", paths: [dev.packageCaches[0].path], sizeBytes: 1,
                                lastAccessed: nil, lastModified: nil, contents: "", whySafe: "", safety: .safe, location: "")
        XCTAssertNotNil(dev.refusal(for: cache, xcodeRunning: false, installRunning: true))
        XCTAssertNil(dev.refusal(for: cache, xcodeRunning: false, installRunning: false))
    }

    func testNewerTagAndDeleteCost() {
        XCTAssertEqual(DockerScanner.newerTag(than: "v1.48.20", in: ["v1.48.20", "v1.70.3", "latest"]), "v1.70.3")
        XCTAssertNil(DockerScanner.newerTag(than: "v1.70.3", in: ["v1.48.20", "v1.70.3"]))
        XCTAssertNil(DockerScanner.newerTag(than: "latest", in: ["v2"]))
        func cost(_ c: ItemCategory, _ s: Safety = .safe) -> DeleteCost {
            DeleteCost(CleanupItem(id: "x", category: c, title: "x", paths: [], sizeBytes: 1, lastAccessed: nil,
                                   lastModified: nil, contents: "", whySafe: "", safety: s, location: ""))
        }
        XCTAssertEqual(cost(.packageCache), .downloaded)
        XCTAssertEqual(cost(.xcodeData), .rebuilt)
        XCTAssertEqual(cost(.appLogs), .lost)
        XCTAssertEqual(cost(.dockerVolumes, .backupFirst), .lost)
    }
}

final class RemainingItemsTests: XCTestCase {
    private func item(_ id: String) -> CleanupItem {
        CleanupItem(id: id, category: .simulator, title: id, paths: [id], sizeBytes: 1,
                    lastAccessed: nil, lastModified: nil, contents: "", whySafe: "",
                    safety: .checkFirst, location: id)
    }

    func testRemovedItemsLeaveTheListAtOnce() {
        let items = ["/d/A", "/d/A#cache", "/d/AB", "/d/B#cache"].map(item)
        let left = Rescan.remaining(items, after: ["/d/A", "/d/B#cache"])
        XCTAssertEqual(left.map(\.id), ["/d/AB"])
    }
}
