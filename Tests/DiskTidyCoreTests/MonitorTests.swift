import XCTest
@testable import DiskTidyCore

final class MonitorTests: XCTestCase {
    var home = ""

    override func setUpWithError() throws {
        home = (NSTemporaryDirectory() as NSString).resolvingSymlinksInPath + "/dt-monitor-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: home) }

    private func dir(_ p: String) throws -> String {
        try FileManager.default.createDirectory(atPath: home + "/" + p, withIntermediateDirectories: true)
        return home + "/" + p
    }

    private func device(_ udid: String, state: Int) throws -> String {
        let d = try dir("Library/Developer/CoreSimulator/Devices/" + udid)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["name": "Test", "state": state], format: .xml, options: 0)
        try plist.write(to: URL(fileURLWithPath: d + "/device.plist"))
        return d
    }

    private func item(_ category: ItemCategory, _ path: String, kind: ItemKind = .files) -> CleanupItem {
        CleanupItem(id: path, category: category, kind: kind, title: "t", paths: [path], sizeBytes: 1,
                    lastAccessed: nil, lastModified: nil, contents: "", whySafe: "", safety: .safe, location: path)
    }

    func testOnlyKnownCachesAreAllowed() throws {
        let s = DeveloperScanner(home: home)
        XCTAssertTrue(s.isAllowed(try dir(".npm/_cacache")))
        XCTAssertTrue(s.isAllowed(try dir("Library/Developer/Xcode/DerivedData/App-abc")))
        XCTAssertFalse(s.isAllowed(try dir("Library/Developer/Xcode/Archives/a")))
        XCTAssertFalse(s.isAllowed(try dir("Code/repo")))
        XCTAssertFalse(s.isAllowed(home + "/Library/Developer/Xcode/DerivedData/../Archives"))
        let outside = try dir("Code/precious")
        _ = try dir(".cache")
        try FileManager.default.createSymbolicLink(atPath: home + "/.cache/uv", withDestinationPath: outside)
        XCTAssertFalse(s.isAllowed(home + "/.cache/uv"))
    }

    func testBootedSimulatorIsRefused() throws {
        let s = DeveloperScanner(home: home)
        let booted = try device("AAA", state: 3), off = try device("BBB", state: 1)
        let cache = "/data/x/SnapshotCache.cachedb"
        XCTAssertNotNil(s.refusal(for: item(.simulator, booted, kind: .simulator(udid: "AAA")), xcodeRunning: false))
        XCTAssertNotNil(s.refusal(for: item(.simulator, off, kind: .simulator(udid: "missing")), xcodeRunning: false))
        XCTAssertNil(s.refusal(for: item(.simulator, off, kind: .simulator(udid: "BBB")), xcodeRunning: false))
        XCTAssertNotNil(s.refusal(for: item(.simulatorCache, booted + cache), xcodeRunning: false))
        XCTAssertNil(s.refusal(for: item(.simulatorCache, off + cache), xcodeRunning: false))
    }

    func testDeleteRefusesXcodeDataWhileXcodeRuns() throws {
        let p = try dir("Library/Developer/Xcode/DerivedData/App-abc")
        let cleaner = Cleaner(home: home, docker: nil, colima: nil)
        cleaner.xcodeRunning = { true }
        XCTAssertEqual(cleaner.delete([item(.xcodeData, p)]).completed, [])
        XCTAssertTrue(FileStats.exists(p))
        cleaner.xcodeRunning = { false }
        XCTAssertEqual(cleaner.delete([item(.xcodeData, p)]).completed, [p])
        XCTAssertFalse(FileStats.exists(p))
    }

    func testOnlyLeftoverColimaDisksCanBeDeleted() throws {
        let disks = ".colima/_lima/_disks/"
        let orphan = try dir(disks + "colima-old")
        let attached = try dir(disks + "colima-busy")
        try Data().write(to: URL(fileURLWithPath: attached + "/in_use_by"))
        let hasVM = try dir(disks + "colima-vm"); _ = try dir(".colima/_lima/colima-vm")
        let hasProfile = try dir(disks + "colima-kept"); _ = try dir(".colima/kept")
        let main = try dir(disks + "colima"); _ = try dir(".colima/default")
        let s = DeveloperScanner(home: home)
        XCTAssertTrue(s.isAllowed(orphan))
        for p in [attached, hasVM, hasProfile, main] { XCTAssertFalse(s.isAllowed(p), p) }

        let cleaner = Cleaner(home: home, docker: nil, colima: nil)
        _ = try dir(".colima/old")   // the profile came back after the scan
        XCTAssertEqual(cleaner.delete([item(.colimaDisk, orphan)]).completed, [])
        XCTAssertTrue(FileStats.exists(orphan))
    }

    func testEveryCategoryIsInExactlyOneSidebarSection() {
        let listed = Area.allCases.flatMap(\.categories)
        XCTAssertEqual(listed.count, ItemCategory.allCases.count)
        XCTAssertEqual(Set(listed), Set(ItemCategory.allCases))
    }

    func testSimulatorsAndColimaDisksCannotBeBackedUp() {
        XCTAssertFalse(item(.simulator, "/a", kind: .simulator(udid: "A")).canBackUp)
        XCTAssertFalse(item(.colimaDisk, "/a").canBackUp)
        XCTAssertTrue(item(.packageCache, "/a").canBackUp)
    }

    func testDatabaseVolumesAreMoveOnly() {
        XCTAssertEqual(DockerScanner.volumeSafety("supabase_db_exampleapp"), .moveOnly)
        XCTAssertEqual(DockerScanner.volumeSafety("app_postgres_data"), .moveOnly)
        XCTAssertEqual(DockerScanner.volumeSafety("node_modules_cache"), .backupFirst)
    }

    func testTargetsDoNotNest() throws {
        for p in ["Code/a", "Library/Caches", "Library/Developer/Xcode", "Library/Developer/CoreSimulator/Devices/AAA",
                  "Library/Application Support/X", "Library/Containers/y", "Pictures", ".npm"] { _ = try dir(p) }
        let t = Monitor.targets(home: home)
        XCTAssertTrue(t.contains(home + "/Library/Developer/CoreSimulator/Devices/AAA"))
        XCTAssertFalse(t.contains(home + "/Pictures"))
        XCTAssertFalse(t.contains(home + "/Library/Containers"))
        for a in t { XCTAssertFalse(t.contains { $0 != a && $0.hasPrefix(a + "/") }, a) }
    }

    func testParsing() {
        XCTAssertEqual(Monitor.parseDU("4\t/a b\nbad line\n"), ["/a b": 4096])
        XCTAssertEqual(Monitor.parseSwap("total = 13312.00M  used = 12.00M  free = 1.00M  (encrypted)"), 12 << 20)
        XCTAssertNil(Monitor.parseSwap(""))
    }

    func testGrowthAndHistory() {
        let gb: Int64 = 1 << 30
        let now = Date()
        let file = home + "/h/history.json"
        Monitor.append(Snapshot(date: now - 40 * 86400, free: 0, sizes: [:]), to: file)
        Monitor.append(Snapshot(date: now - 2 * 86400, free: 9, sizes: ["a": gb, "b": gb]), to: file)
        Monitor.append(Snapshot(date: now - 3600, free: 9, sizes: ["a": 2 * gb, "b": gb]), to: file)
        let h = Monitor.append(Snapshot(date: now, free: 9, sizes: ["a": 4 * gb, "b": gb]), to: file)
        XCTAssertEqual(h.count, 3, "old snapshots are pruned")
        XCTAssertEqual(Monitor.growth(h, window: 86400).map(\.delta), [3 * gb])
        XCTAssertEqual(Monitor.growth(h, window: 600).map(\.delta), [2 * gb])
        XCTAssertEqual(Monitor.load(file), h)
    }

    func testRemovedItemsComeOffTheNewestRecord() {
        let file = home + "/history.json", gb: Int64 = 1 << 30, now = Date()
        Monitor.append(Snapshot(date: now - 7200, free: 0, sizes: ["/d": gb, "/e": gb]), to: file)
        Monitor.append(Snapshot(date: now, free: 0, sizes: ["/d": 5 * gb, "/e": 3 * gb]), to: file)
        let removed = CleanupItem(id: "/d/x", category: .xcodeData, title: "t", paths: ["/d/x"], sizeBytes: 4 * gb,
                                  lastAccessed: nil, lastModified: nil, contents: "", whySafe: "", safety: .safe, location: "/d")
        let h = Monitor.forget([removed], in: file)
        XCTAssertEqual(h.last?.sizes, ["/d": gb, "/e": 3 * gb])
        XCTAssertEqual(h.last?.date, Monitor.load(file).last?.date)
        XCTAssertEqual(Monitor.growth(h, window: 86400).map(\.path), ["/e"])
    }

    func testAlerts() {
        let gb: Int64 = 1_000_000_000
        XCTAssertEqual(Monitor.alerts(free: 100 * gb, previous: nil, anchor: nil).messages, [])
        let drop = Monitor.alerts(free: 94 * gb, previous: 100 * gb, anchor: 100 * gb)
        XCTAssertEqual(drop.messages.count, 1)
        XCTAssertEqual(Monitor.alerts(free: 93 * gb, previous: 94 * gb, anchor: drop.anchor).messages, [])
        XCTAssertEqual(Monitor.alerts(free: 29 * gb, previous: 31 * gb, anchor: 31 * gb).messages.count, 1)
        XCTAssertEqual(Monitor.alerts(free: 28 * gb, previous: 29 * gb, anchor: 29 * gb).messages, [])
    }

    func testCauseNamesTheItemAndItsReturn() {
        let gb: Int64 = 1 << 30
        let now = Date()
        func snap(_ ago: Double, sim: Int64, cache: Int64, folder: Int64) -> Snapshot {
            Snapshot(date: now - ago, free: 9, sizes: ["/d/U": folder],
                     items: ["/d/U": TrackedItem(title: "iPad", bytes: sim),
                             "/d/U#cache": TrackedItem(title: "iPad wallpaper cache", bytes: cache)])
        }
        // The simulator's own size does not include its wallpaper cache.
        let before = snap(3600, sim: 2 * gb, cache: 0, folder: 2 * gb)
        let after = snap(0, sim: 3 * gb, cache: 5 * gb, folder: 8 * gb)
        let cleared = [Cleanup(date: now - 12 * 86400, itemID: "/d/U#cache", title: "", bytes: 8 * gb, action: "Delete")]
        let cause = Monitor.cause(from: before, to: after, cleanups: cleared)
        XCTAssertEqual(cause?.itemID, "/d/U#cache")
        XCTAssertEqual(cause?.message, "iPad wallpaper cache grew by 5.37 GB. Back to 5.37 GB, 12 days after you cleared it.")
        XCTAssertEqual(Monitor.itemID(behind: "/d/U", delta: 6 * gb, from: before, to: after), "/d/U#cache")
        XCTAssertNil(Monitor.itemID(behind: "/other", delta: gb, from: before, to: after))
    }

    func testCauseFallsBackToTheFolder() {
        let gb: Int64 = 1 << 30
        let before = Snapshot(date: Date() - 3600, free: 9, sizes: ["/x": gb], items: [:])
        let after = Snapshot(date: Date(), free: 9, sizes: ["/x": 7 * gb],
                             items: ["image:abc": TrackedItem(title: "img", bytes: 9 * gb)])
        // Docker was not measured before, so its image is not "new growth".
        XCTAssertEqual(Monitor.cause(from: before, to: after, cleanups: []),
                       Cause(itemID: nil, message: "/x grew by 6.44 GB."))
    }

    func testRegrowthNeedsHalfAndAtLeastOneGigabyte() {
        let gb: Int64 = 1 << 30
        let cleared = [Cleanup(date: Date(), itemID: "a", title: "", bytes: 8 * gb, action: "Delete")]
        XCTAssertNil(Cleanup.regrowth(of: "a", bytes: 3 * gb, in: cleared))
        XCTAssertNotNil(Cleanup.regrowth(of: "a", bytes: 4 * gb, in: cleared))
        XCTAssertNil(Cleanup.regrowth(of: "b", bytes: 9 * gb, in: cleared))
    }

    func testRecordsAndOldHistoryLoad() throws {
        let file = home + "/c/cleanups.json"
        let one = Cleanup(date: Date(), itemID: "a", title: "A", bytes: 1, action: "Delete")
        Cleanup.record([Cleanup(date: Date() - 400 * 86400, itemID: "old", title: "", bytes: 1, action: "Delete")], to: file)
        Cleanup.record([one], to: file)
        XCTAssertEqual(Cleanup.load(file).map(\.itemID), ["a"])
        let old = #"[{"date":1,"free":2,"sizes":{}}]"#
        try old.write(toFile: home + "/old.json", atomically: true, encoding: .utf8)
        XCTAssertEqual(Monitor.load(home + "/old.json").count, 1)
    }

    func testTrackedItemsSkipTranscripts() throws {
        for p in [".claude/projects/x", "Library/Logs/Claude"] {
            let d = try dir(p)
            try Data(count: 5000).write(to: URL(fileURLWithPath: d + "/a.jsonl"))
        }
        let items = Monitor.trackedItems(home: home, docker: nil)
        XCTAssertEqual(Array(items.keys), [home + "/Library/Logs/Claude"])
    }

    func testLargerAppGrowthBeatsTheSimulatorCache() {
        let gb: Int64 = 1 << 30
        func snap(_ ago: Double, _ sim: Int64, _ cache: Int64) -> Snapshot {
            Snapshot(date: Date() - ago, free: 9, sizes: ["/d/U": sim + cache],
                     items: ["/d/U": TrackedItem(title: "iPad", bytes: sim), "/d/U#cache": TrackedItem(title: "cache", bytes: cache)])
        }
        XCTAssertEqual(Monitor.cause(from: snap(3600, gb, gb), to: snap(0, 4 * gb, 3 * gb), cleanups: [])?.itemID, "/d/U")
    }

    func testDockerGrowthCountsWhenItWasMeasuredAndEmpty() {
        let before = Snapshot(date: Date() - 3600, free: 9, sizes: [:], items: [:], dockerReady: true)
        let after = Snapshot(date: Date(), free: 9, sizes: [:], items: ["image:a": TrackedItem(title: "img", bytes: 8 << 30)], dockerReady: true)
        XCTAssertEqual(Monitor.cause(from: before, to: after, cleanups: [])?.itemID, "image:a")
    }

    func testSlowFall() {
        let gb: Int64 = 1 << 30
        let history = [Snapshot(date: Date() - 80_000, free: 60 * gb, sizes: [:]), Snapshot(date: Date() - 90_000, free: 90 * gb, sizes: [:])]
        XCTAssertEqual(Monitor.slowFall(history, free: 44 * gb), 16 * gb)
        XCTAssertNil(Monitor.slowFall(history, free: 50 * gb))
    }

    func testOneWalkSizesFoldersAndItems() throws {
        let home = NSTemporaryDirectory() + "disktidy-walk-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: home) }
        let app = home + "/Library/Developer/Xcode/DerivedData/App"
        try FileManager.default.createDirectory(atPath: app, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: app + "/a", contents: Data(count: 110 << 20))
        let snapshot = try XCTUnwrap(Monitor.take(home: home))
        XCTAssertEqual(Set(snapshot.sizes.keys).subtracting(["Swap"]), Set(Monitor.targets(home: home)))
        XCTAssertEqual(snapshot.items?[app]?.bytes, FileStats.usage(of: app).allocatedBytes)
    }

    func testHistoryCompactsOlderThanSevenDaysToOnePerDay() {
        let now = Date()
        let day10Morning = now.addingTimeInterval(-10 * 86400 - 3600)
        let day10Evening = now.addingTimeInterval(-10 * 86400)
        let recent1 = now.addingTimeInterval(-2 * 86400)
        let recent2 = now.addingTimeInterval(-3600)
        let ancient = now.addingTimeInterval(-40 * 86400)
        let raw = [
            Snapshot(date: ancient, free: 1, sizes: [:]),
            Snapshot(date: day10Morning, free: 2, sizes: [:]),
            Snapshot(date: day10Evening, free: 3, sizes: [:]),
            Snapshot(date: recent1, free: 4, sizes: [:]),
            Snapshot(date: recent2, free: 5, sizes: [:]),
        ]
        let compacted = Monitor.compact(raw, now: now)
        XCTAssertEqual(compacted.map(\.free), [3, 4, 5])
    }

    func testSimulatorRuntimeParsingAndExpandedCaches() throws {
        let json = """
        {
          "RT-1": {
            "platformIdentifier": "com.apple.platform.iphonesimulator",
            "version": "18.2",
            "build": "22C150",
            "sizeBytes": 8500000000,
            "isInternal": false,
            "deletable": true,
            "lastUsedAt": "2026-10-01T10:00:00Z"
          },
          "RT-INTERNAL": {
            "platformIdentifier": "com.apple.platform.iphonesimulator",
            "version": "19.0",
            "sizeBytes": 9000000000,
            "isInternal": true,
            "deletable": false
          }
        }
        """
        let runtimes = DeveloperScanner.parseSimulatorRuntimes(Data(json.utf8))
        XCTAssertEqual(runtimes.count, 1)
        XCTAssertEqual(runtimes[0].id, "simruntime:RT-1")
        XCTAssertEqual(runtimes[0].safety, .checkFirst)
        XCTAssertFalse(runtimes[0].canBackUp)
        XCTAssertTrue(runtimes[0].title.contains("18.2"))

        let dev = DeveloperScanner(home: home)
        XCTAssertTrue(dev.isAllowed(try dir(".cargo/registry/cache")))
        XCTAssertTrue(dev.isAllowed(try dir(".bun/install/cache")))
        XCTAssertTrue(dev.isAllowed(try dir(".cache/huggingface")))
        XCTAssertTrue(dev.isAllowed(try dir("Library/Developer/CoreSimulator/Caches/dyld")))
        XCTAssertTrue(dev.isAllowed(try dir("Library/Developer/Xcode/UserData/Previews/Simulator Devices")))
        XCTAssertTrue(dev.isAllowed(try dir("Library/Caches/ms-playwright")))
    }

    func testPreferencesPersistence() throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: "disktidy-prefs-test"))
        defer { store.removePersistentDomain(forName: "disktidy-prefs-test") }
        store.removePersistentDomain(forName: "disktidy-prefs-test")
        var prefs = AppPreferences(home: home)
        prefs.lowFreeGB = 45
        prefs.sharpDropGB = 8
        prefs.slowDropGB = 20
        prefs.codeRoots = [home + "/Code", home + "/Projects"]
        prefs.ignoredIDs = ["item-1", "item-2"]
        prefs.save(to: store)
        XCTAssertEqual(AppPreferences.load(home: home, from: store), prefs)
    }
}
