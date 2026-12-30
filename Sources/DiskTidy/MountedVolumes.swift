import AppKit
import DiskTidyCore
import Foundation
import Observation

struct ExternalDrive: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let name: String
    let freeBytes: Int64
}

@MainActor
@Observable
final class ExternalDrives {
    private(set) var drives: [ExternalDrive] = []
    /// Optional callback fired when a newly mounted external volume already holds a `DiskTidyBackup` folder.
    @ObservationIgnored var onKnownBackupDriveMounted: ((ExternalDrive) -> Void)?
    @ObservationIgnored private var knownPaths: Set<String> = []
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init() {
        refresh(notifyMounted: false)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            let isMount = name == NSWorkspace.didMountNotification
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refresh(notifyMounted: isMount)
                }
            }
            observers.append(token)
        }
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers {
            center.removeObserver(observer)
        }
    }

    func refresh(notifyMounted: Bool = false) {
        let keys: [URLResourceKey] = [
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsLocalKey,
            .volumeIsReadOnlyKey,
            .volumeNameKey,
        ]
        let keySet = Set(keys)
        let homeDevice = FileStats.deviceID(of: NSHomeDirectory())
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        var found: [ExternalDrive] = []
        for url in urls {
            if let homeDevice, FileStats.deviceID(of: url.path) == homeDevice {
                continue
            }
            let values = try? url.resourceValues(forKeys: keySet)
            if values?.volumeIsReadOnly == true {
                continue
            }
            let isRemovable = values?.volumeIsRemovable == true
            let isInternal = values?.volumeIsInternal ?? (values?.volumeIsLocal == true)
            guard isRemovable || !isInternal else {
                continue
            }
            let volumeName = values?.volumeName
            let name = (volumeName?.isEmpty == false ? volumeName : nil) ?? url.lastPathComponent
            let freeBytes = FileStats.freeSpace(at: url.path)
            found.append(ExternalDrive(url: url, name: name, freeBytes: freeBytes))
        }

        let sorted = found.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return $0.url.path < $1.url.path
        }
        let previous = knownPaths
        knownPaths = Set(sorted.map(\.id))
        drives = sorted
        if notifyMounted, let callback = onKnownBackupDriveMounted {
            for drive in sorted where !previous.contains(drive.id) {
                if FileStats.isDirectory(drive.url.path + "/DiskTidyBackup") {
                    callback(drive)
                }
            }
        }
    }
}
