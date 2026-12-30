import XCTest
@testable import DiskTidyCore

final class ArchiveIndexTests: XCTestCase {
    private var tempDir = ""
    private var indexFile = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        tempDir = NSTemporaryDirectory() + "disktidy-archive-" + UUID().uuidString
        indexFile = tempDir + "/Application Support/DiskTidy/archive-index.json"
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: tempDir)
    }

    func testUpsertCreatesUpdatesSortsNewestFirstAndRoundTrips() {
        let olderDate = Date(timeIntervalSince1970: 1_700_000_000)
        let newerDate = Date(timeIntervalSince1970: 1_700_100_000)
        let updatedDate = Date(timeIntervalSince1970: 1_700_200_000)

        let older = ArchiveRecord(
            backupFolder: "/Volumes/BackupSSD/DiskTidyBackup/20231114_100000",
            driveName: "BackupSSD",
            drivePath: "/Volumes/BackupSSD",
            date: olderDate,
            entries: [
                ArchiveEntry(id: "/Users/test/DerivedData", title: "DerivedData",
                             subtitle: "~/Library/Developer/Xcode/DerivedData", sizeBytes: 1_024, kind: "file")
            ]
        )
        let newer = ArchiveRecord(
            backupFolder: "/Volumes/ArchiveDrive/DiskTidyBackup/20231115_120000",
            driveName: "ArchiveDrive",
            drivePath: "/Volumes/ArchiveDrive",
            date: newerDate,
            entries: [
                ArchiveEntry(id: "image:alpine:3.19", title: "Docker image alpine:3.19",
                             subtitle: "alpine_3.19.tar", sizeBytes: 2_048, kind: "dockerImage")
            ]
        )

        var records = ArchiveIndex.upsert(older, to: indexFile)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].totalBytes, 1_024)

        records = ArchiveIndex.upsert(newer, to: indexFile)
        XCTAssertEqual(records.map(\.backupFolder), [newer.backupFolder, older.backupFolder])

        let replacement = ArchiveRecord(
            backupFolder: older.backupFolder,
            driveName: "BackupSSD",
            drivePath: "/Volumes/BackupSSD",
            date: updatedDate,
            entries: [
                ArchiveEntry(id: "/Users/test/DerivedData", title: "DerivedData",
                             subtitle: "~/Library/Developer/Xcode/DerivedData", sizeBytes: 4_096, kind: "file"),
                ArchiveEntry(id: "/Users/test/Cache", title: "Cache",
                             subtitle: "~/Library/Caches/Test", sizeBytes: 512, kind: "file")
            ]
        )
        records = ArchiveIndex.upsert(replacement, to: indexFile)
        XCTAssertEqual(records.count, 2, "Updating same backupFolder must not create a duplicate")
        XCTAssertEqual(records.map(\.backupFolder), [older.backupFolder, newer.backupFolder],
                       "Updated record with newest date should sort first")
        XCTAssertEqual(records[0].totalBytes, 4_608)

        let loaded = ArchiveIndex.load(indexFile)
        XCTAssertEqual(loaded, records)
    }

    func testRecordFromBackupSetConvertsFileImageAndVolumeEntries() {
        let date = Date(timeIntervalSince1970: 1_710_000_000)
        let rich = [
            BackupEntry(id: "/Users/dev/Library/Caches/CocoaPods",
                        title: "CocoaPods",
                        subtitle: "~/Library/Caches/CocoaPods",
                        sizeBytes: 5_000),
            BackupEntry(id: "image:/Volumes/Ext/DiskTidyBackup/20240309/docker-images/postgres.tar",
                        title: "Docker image postgres:16",
                        subtitle: "postgres.tar",
                        sizeBytes: 120_000),
            BackupEntry(id: "volume:pgdata",
                        title: "Docker volume pgdata",
                        subtitle: "pgdata.tar.gz",
                        sizeBytes: 45_000)
        ]
        let set = BackupSet(
            folder: "/Volumes/Ext/DiskTidyBackup/20240309_120000",
            date: date,
            files: ["/Users/dev/Library/Caches/CocoaPods"],
            dockerImages: [("postgres:16", "/Volumes/Ext/DiskTidyBackup/20240309/docker-images/postgres.tar")],
            dockerVolumes: [("pgdata", "/Volumes/Ext/DiskTidyBackup/20240309/docker-volumes/pgdata.tar.gz")],
            richEntries: rich
        )

        let records = ArchiveIndex.record(from: set, driveName: "Ext", drivePath: "/Volumes/Ext", to: indexFile)
        XCTAssertEqual(records.count, 1)

        let rec = records[0]
        XCTAssertEqual(rec.id, set.folder)
        XCTAssertEqual(rec.backupFolder, set.folder)
        XCTAssertEqual(rec.driveName, "Ext")
        XCTAssertEqual(rec.drivePath, "/Volumes/Ext")
        XCTAssertEqual(rec.date, date)
        XCTAssertEqual(rec.totalBytes, 170_000)
        XCTAssertEqual(rec.entries.count, 3)

        XCTAssertEqual(rec.entries[0].kind, "file")
        XCTAssertEqual(rec.entries[0].title, "CocoaPods")
        XCTAssertEqual(rec.entries[1].kind, "dockerImage")
        XCTAssertEqual(rec.entries[1].title, "Docker image postgres:16")
        XCTAssertEqual(rec.entries[2].kind, "dockerVolume")
        XCTAssertEqual(rec.entries[2].title, "Docker volume pgdata")
    }

    func testSearchMatchesTitlesSubtitlesAndDriveNamesCaseInsensitively() {
        let oldRecord = ArchiveRecord(
            backupFolder: "/Volumes/BlueSSD/DiskTidyBackup/20240101_090000",
            driveName: "BlueSSD",
            drivePath: "/Volumes/BlueSSD",
            date: Date(timeIntervalSince1970: 1_704_100_000),
            entries: [
                ArchiveEntry(id: "/Users/dev/Xcode/DerivedData", title: "Xcode DerivedData",
                             subtitle: "~/Library/Developer/Xcode/DerivedData", sizeBytes: 1_000, kind: "file"),
                ArchiveEntry(id: "volume:redis_data", title: "Docker volume redis_data",
                             subtitle: "redis_data.tar.gz", sizeBytes: 2_000, kind: "dockerVolume")
            ]
        )
        let newRecord = ArchiveRecord(
            backupFolder: "/Volumes/RedDrive/DiskTidyBackup/20240201_090000",
            driveName: "RedDrive",
            drivePath: "/Volumes/RedDrive",
            date: Date(timeIntervalSince1970: 1_706_778_000),
            entries: [
                ArchiveEntry(id: "image:nginx:latest", title: "Docker image nginx:latest",
                             subtitle: "nginx_latest.tar", sizeBytes: 3_000, kind: "dockerImage")
            ]
        )

        let records = [oldRecord, newRecord]

        let allMatches = ArchiveIndex.search("", in: records)
        XCTAssertEqual(allMatches.count, 3)
        XCTAssertEqual(allMatches.map(\.entry.id), [
            "image:nginx:latest",
            "/Users/dev/Xcode/DerivedData",
            "volume:redis_data"
        ], "Empty query should return all entries ordered newest record first")
        XCTAssertEqual(allMatches[0].id, newRecord.backupFolder + "::image:nginx:latest")

        let titleMatches = ArchiveIndex.search("NGINX", in: records)
        XCTAssertEqual(titleMatches.map(\.entry.id), ["image:nginx:latest"])

        let subtitleMatches = ArchiveIndex.search("developer/xcode", in: records)
        XCTAssertEqual(subtitleMatches.map(\.entry.id), ["/Users/dev/Xcode/DerivedData"])

        let driveMatches = ArchiveIndex.search("bluessd", in: records)
        XCTAssertEqual(driveMatches.map(\.entry.id), [
            "/Users/dev/Xcode/DerivedData",
            "volume:redis_data"
        ])

        let noMatches = ArchiveIndex.search("nonexistent-item", in: records)
        XCTAssertTrue(noMatches.isEmpty)
    }
}
