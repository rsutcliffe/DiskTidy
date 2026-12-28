import DiskTidyCore
import Foundation
import Observation
import ServiceManagement
import UserNotifications

/// Reads free space every few seconds, checks alerts every five minutes and records folder sizes every hour.
@MainActor
@Observable
final class MonitorModel {
    var free: Int64 = FileStats.freeSpace(at: NSHomeDirectory())
    var history: [Snapshot] = []
    /// Simulator names by device folder, read off the main thread.
    var names: [String: String] = [:]
    var measuring = false
    var startAtLogin = SMAppService.mainApp.status == .enabled
    var loginError: String?
    @ObservationIgnored private var previous: Int64?
    @ObservationIgnored private var anchor: Int64?
    @ObservationIgnored private var measureTask: Task<Void, Never>?

    var freeLabel: String { "\(Int((Double(free) / 1e9).rounded())) GB" }

    init() {
        // Notifications and login items need the bundled app, not `swift run`.
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        // The one reading the menu bar and the window both show, so they cannot disagree.
        Task { [weak self] in
            while self != nil {
                try? await Task.sleep(for: .seconds(5))
                self?.free = FileStats.freeSpace(at: NSHomeDirectory())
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
        let result = Monitor.alerts(free: free, previous: previous, anchor: anchor)
        previous = free
        anchor = result.anchor
        var messages = result.messages
        let lastSlow = UserDefaults.standard.double(forKey: "alerts.slowFall")
        if Date().timeIntervalSince1970 - lastSlow >= 86400, let fall = Monitor.slowFall(history, free: free) {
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
        if let running = measureTask {
            await running.value
            await measure()
        } else {
            await use(Monitor.forget(removed, in: Monitor.historyFile()))
        }
    }

    private func use(_ snapshots: [Snapshot]) async {
        history = snapshots
        let paths = Array(snapshots.last?.sizes.keys ?? [:].keys)
        names = await Task.detached {
            let developer = DeveloperScanner()
            let devices = "/Library/Developer/CoreSimulator/Devices/"
            var out: [String: String] = [:]
            for path in paths {
                guard let r = path.range(of: devices) else { continue }
                let udid = String(path[r.upperBound...])
                out[path] = developer.device(udid: udid)?.name ?? udid
            }
            return out
        }.value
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
