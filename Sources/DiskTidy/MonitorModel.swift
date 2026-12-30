import DiskTidyCore
import Foundation
import Observation
import ServiceManagement
import UserNotifications

struct GrowthRow: Identifiable, Equatable {
    let growth: Growth
    let target: String?
    var id: String { growth.id }
}

/// Reads free space every few seconds while visible (every minute in the background),
/// checks alerts every five minutes and records folder sizes every hour.
@MainActor
@Observable
final class MonitorModel {
    var free: Int64 = FileStats.freeSpace(at: NSHomeDirectory())
    var history: [Snapshot] = []
    /// Simulator names by device folder, read off the main thread.
    var names: [String: String] = [:]
    /// Cached growth rows for 24 h and 7 d, recomputed only when `history` changes.
    private(set) var growth24h: [GrowthRow] = []
    private(set) var growth7d: [GrowthRow] = []
    var measuring = false
    var startAtLogin = SMAppService.mainApp.status == .enabled
    var loginError: String?
    @ObservationIgnored private var previous: Int64?
    @ObservationIgnored private var anchor: Int64?
    @ObservationIgnored private var measureTask: Task<Void, Never>?
    @ObservationIgnored private var visibleCount = 0

    var freeLabel: String { "\(Int((Double(free) / 1e9).rounded())) GB" }

    func beginVisible() {
        visibleCount += 1
        free = FileStats.freeSpace(at: NSHomeDirectory())
    }

    func endVisible() {
        visibleCount = max(0, visibleCount - 1)
    }

    func growthRows(days: Int) -> [GrowthRow] {
        days == 7 ? growth7d : growth24h
    }

    init() {
        // Notifications and login items need the bundled app, not `swift run`.
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        // Poll every 5 seconds while a window or menu popover is open, and every 60 seconds in the background.
        Task { [weak self] in
            while let self {
                let interval: Int = self.visibleCount > 0 ? 5 : 60
                try? await Task.sleep(for: .seconds(interval))
                self.free = FileStats.freeSpace(at: NSHomeDirectory())
            }
        }
        Task { [weak self] in
            let saved = await Task.detached { Monitor.load(Monitor.historyFile()) }.value
            await self?.use(saved)
            while let self {
                await self.tick()
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    private func tick() async {
        free = FileStats.freeSpace(at: NSHomeDirectory())
        let prefs = AppPreferences.load()
        let result = Monitor.alerts(free: free, previous: previous, anchor: anchor,
                                    lowLimit: prefs.lowFreeBytes, dropLimit: prefs.sharpDropBytes)
        previous = free
        anchor = result.anchor
        var messages = result.messages
        let lastSlow = UserDefaults.standard.double(forKey: "alerts.slowFall")
        if Date().timeIntervalSince1970 - lastSlow >= 86400,
           let fall = Monitor.slowFall(history, free: free, threshold: prefs.slowDropBytes) {
            messages.append("Free space fell by \(Format.bytes(fall)) over the last day, to \(Format.bytes(free)).")
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "alerts.slowFall")
        }
        // Tell at once; what caused it is added when the measurement, which takes minutes, is done.
        let sent = messages.map { (id: UUID().uuidString, message: $0) }
        sent.forEach { notify($0.message, id: $0.id, cause: nil) }
        let due = history.last.map({ Date().timeIntervalSince($0.date) >= 3600 }) ?? true
        guard due || !sent.isEmpty else { return }
        let before = history.last
        await measure()
        if let before, let after = history.last, after.date > before.date,
           let cause = Monitor.cause(from: before, to: after, cleanups: await Task.detached { Cleanup.load(Cleanup.file()) }.value) {
            sent.forEach { notify($0.message, id: $0.id, cause: cause) }
        }
        anchor = free   // a fall is measured from the last hourly check
    }

    /// Measures the folders. A second caller waits for the measurement already running.
    func measure() async {
        if let running = measureTask { return await running.value }
        measuring = true
        let task = Task {
            let updated = await Task.detached(priority: .utility) {
                Monitor.take().map { Monitor.append($0, to: Monitor.historyFile()) }
            }.value
            if let updated { await use(updated) }
            free = FileStats.freeSpace(at: NSHomeDirectory())
            measureTask = nil
            measuring = false
        }
        measureTask = task
        await task.value
    }

    /// Brings the folder figures up to date after a removal. A measurement already running may have
    /// read what has since gone, so that case measures again.
    func forget(_ removed: [CleanupItem]) async {
        let dockerCategories: Set<ItemCategory> = [.dockerImages, .dockerVolumes, .dockerBuildCache]
        let touchedDocker = removed.contains { dockerCategories.contains($0.category) }
        if let running = measureTask {
            await running.value
            await measure()
        } else {
            let updated = await Task.detached(priority: .utility) {
                Monitor.forget(removed, in: Monitor.historyFile())
            }.value
            await use(updated)
            if touchedDocker {
                // Colima disk size changed via fstrim; refresh just the Colima disk folder figures.
                let refreshed = await Task.detached(priority: .utility) {
                    Monitor.refreshColimaDisks(in: Monitor.historyFile())
                }.value
                if !refreshed.isEmpty { await use(refreshed) }
            }
        }
    }

    private func use(_ snapshots: [Snapshot]) async {
        history = snapshots
        let (g24, g7, resolvedNames) = await Task.detached(priority: .utility) {
            func buildRows(days: Int) -> [GrowthRow] {
                let window = Double(days) * 86400
                let grown = Monitor.growth(snapshots, window: window)
                let after = snapshots.last
                let before = Monitor.base(snapshots, window: window)
                return grown.map { g in
                    var target: String?
                    if let after, let before, let id = Monitor.itemID(behind: g.path, delta: g.delta, from: before, to: after) {
                        target = id
                    } else if g.path.contains("/.colima/") {
                        target = AppModel.areaPrefix + Area.docker.rawValue
                    }
                    return GrowthRow(growth: g, target: target)
                }
            }
            let developer = DeveloperScanner()
            let devices = "/Library/Developer/CoreSimulator/Devices/"
            var out: [String: String] = [:]
            for path in snapshots.last?.sizes.keys ?? [:].keys {
                guard let r = path.range(of: devices) else { continue }
                let udid = String(path[r.upperBound...])
                out[path] = developer.device(udid: udid)?.name ?? udid
            }
            return (buildRows(days: 1), buildRows(days: 7), out)
        }.value
        growth24h = g24
        growth7d = g7
        names = resolvedNames
    }

    func setStartAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        startAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Gently reminds the user once per day when a known backup drive is mounted and >= 5 GB can be offloaded.
    func notifyBackupDriveMounted(drive: ExternalDrive, eligibleBytes: Int64) {
        let prefs = AppPreferences.load()
        guard prefs.backupDriveReminder, eligibleBytes >= 5_000_000_000 else { return }
        let key = "alerts.driveMount." + drive.url.path
        let last = UserDefaults.standard.double(forKey: key)
        guard Date().timeIntervalSince1970 - last >= 86400 else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        AppLog.monitor.info("Known backup drive mounted: \(drive.name, privacy: .public)")
        notify("\(drive.name) is connected. You have \(Format.bytes(eligibleBytes)) of backup-recommended or Move only items ready to offload.",
               id: "drive-mount-" + drive.name, cause: nil)
    }

    /// Sending again with the same id replaces the notification.
    private func notify(_ message: String, id: String, cause: Cause?) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = "Disk Tidy"
        content.body = [message, cause?.message].compactMap { $0 }.joined(separator: " ")
        if let id = cause?.itemID { content.userInfo = ["item": id] }
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
}
