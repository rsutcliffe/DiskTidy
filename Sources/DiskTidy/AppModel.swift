import AppKit
import DiskTidyCore
import Observation
import SwiftUI

struct Toast: Identifiable {
    let id = UUID()
    let message: String
    var isError = false
    /// Errors and messages with instructions stay until closed.
    var stays = false
    var folder: String?
}

struct CategoryGroup: Identifiable {
    let category: ItemCategory
    let items: [CleanupItem]
    var id: String { category.rawValue }
    var bytes: Int64 { items.reduce(0) { $0 + $1.sizeBytes } }
}

@MainActor
@Observable
final class AppModel {
    var items: [CleanupItem] = []
    var page: Page? = .overview
    /// Item ids that have grown back since you cleared them, with the sentence to show.
    var regrowth: [String: String] = [:]
    /// The item a notification or growth row asked to see; the list scrolls to it.
    var focusID: String?
    @ObservationIgnored private var requestedID: String?
    var protected: [ProtectedSummary] = []
    /// Report only. Never selectable, and never passed to any action.
    var worktrees: [WorktreeReport] = []
    var selection: Set<String> = []
    var scanning = false
    /// Counts actions that removed something, and what the last one removed, for the folder figures.
    var cleared = 0
    @ObservationIgnored var removed: [CleanupItem] = []
    var working = false
    var dockerStatus: DockerScanner.Status = .notInstalled
    var log: [String] = []
    var rules = TranscriptRules.load() { didSet { rules.save() } }
    var showRestore = false
    var toast: Toast?
    /// Items that cannot be removed right now, with the reason. Checked again when acting.
    var blocked: [String: String] = [:]
    var totalBytes: Int64 = 0
    /// Shown while looking for an item that is not in the list yet.
    var finding = false
    /// How far a move has got, 0 to 1.
    var progress: Double?
    @ObservationIgnored private var cancelFlag = CancelFlag()
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var scannedRules: TranscriptRules?
    /// Earliest access date seen per item this session, so a rescan never makes old items look recently used.
    @ObservationIgnored private var firstSeenAccess: [String: Date] = [:]

    // MARK: Derived

    var sortedItems: [CleanupItem] { items.sorted { $0.sizeBytes > $1.sizeBytes } }

    func items(in area: Area) -> [CleanupItem] { items.filter { area.categories.contains($0.category) } }

    func groups(in area: Area) -> [CategoryGroup] {
        Dictionary(grouping: items(in: area), by: \.category)
            .map { CategoryGroup(category: $0.key, items: $0.value.sorted { $0.sizeBytes > $1.sizeBytes }) }
            .sorted { $0.bytes > $1.bytes }
    }

    var safeItems: [CleanupItem] { items.filter { $0.safety == .safe && blocked[$0.id] == nil } }

    var selectedItems: [CleanupItem] { sortedItems.filter { selection.contains($0.id) } }
    var selectedBytes: Int64 { selectedItems.reduce(0) { $0 + $1.sizeBytes } }
    var selectionHasMoveOnly: Bool { selectedItems.contains { !$0.safety.allowsDelete } }
    var selectionCanBackUp: Bool { selectedItems.allSatisfy(\.canBackUp) }
    var selectionBackupFirstCount: Int { selectedItems.filter { $0.safety == .backupFirst }.count }
    var protectedCount: Int { protected.reduce(0) { $0 + $1.count } }
    var protectedBytes: Int64 { protected.reduce(0) { $0 + $1.bytes } }

    // MARK: Selection

    func binding(for id: String) -> Binding<Bool> {
        Binding(get: { self.selection.contains(id) },
                set: { on in if on { self.selection.insert(id) } else { self.selection.remove(id) } })
    }

    enum GroupState { case none, some, all }

    private func selectable(_ group: CategoryGroup) -> [String] {
        group.items.map(\.id).filter { blocked[$0] == nil }
    }

    func state(of group: CategoryGroup) -> GroupState {
        let ids = selectable(group)
        let n = ids.filter { selection.contains($0) }.count
        return n == 0 ? .none : (n == ids.count ? .all : .some)
    }

    func toggleGroup(_ group: CategoryGroup) {
        let ids = selectable(group)
        if state(of: group) == .all { selection.subtract(ids) } else { selection.formUnion(ids) }
    }

    /// Replaces the selection, so the confirmation lists exactly what will go.
    func selectAllSafe() { selection = Set(safeItems.map(\.id)) }
    func clearSelection() { selection.removeAll() }

    /// Shows one item, ticked. Nothing is removed until you confirm.
    func open(itemID: String) async {
        guard !working else { return }
        if itemID.hasPrefix(Self.areaPrefix) {
            page = Area(rawValue: String(itemID.dropFirst(Self.areaPrefix.count))).map(Page.area) ?? .overview
            return
        }
        requestedID = itemID
        // Go there at once if it is already listed; the scan then checks it again.
        if let item = items.first(where: { $0.id == itemID }) { show(item) } else { finding = true }
        await scan()
    }

    static let areaPrefix = "area:"

    private func show(_ item: CleanupItem) {
        guard let area = Area.allCases.first(where: { $0.categories.contains(item.category) }) else { return }
        page = .area(area)
        focusID = item.id
        // Only this item, so the confirmation cannot include something ticked earlier.
        selection = blocked[item.id] == nil ? [item.id] : []
    }

    private func showRequestedItem() {
        finding = false
        guard let id = requestedID else { return }
        requestedID = nil
        guard let item = items.first(where: { $0.id == id }) else {
            page = .overview
            toast = Toast(message: "That item is no longer there.")
            return
        }
        show(item)
    }

    // MARK: Scan

    /// Only one scan runs at a time. A second caller waits for it, and scans again only if the rules changed.
    func scan() async {
        if let running = scanTask {
            await running.value
            if scannedRules != rules { await scan() }
            return
        }
        let task = Task { await performScan() }
        scanTask = task
        await task.value
    }

    private func performScan() async {
        scanning = true
        let rules = self.rules
        let desktop = claudeDesktopRunning
        let result = await Task.detached(priority: .userInitiated) {
            let scanner = ClaudeScanner(rules: rules)
            let claude = scanner.scan()
            // After the item scan, so reading transcripts here cannot change the dates measured above.
            let worktrees = scanner.scanWorktrees()
            let docker = DockerScanner()
            let status = docker.status()
            let dockerItems = status == .ready ? docker.scan() : []
            let items = claude.items + dockerItems + DeveloperScanner().scan()
            let home = NSHomeDirectory()
            return (items: items, protected: claude.protected, status: status, worktrees: worktrees,
                    blocked: Self.blockedItems(items, desktop: desktop), cleanups: Cleanup.load(Cleanup.file()),
                    total: FileStats.totalSpace(at: home))
        }.value
        items = result.items.map { item in
            guard let seen = firstSeenAccess[item.id] else {
                if let a = item.lastAccessed { firstSeenAccess[item.id] = a }
                return item
            }
            return (item.lastAccessed ?? .distantFuture) > seen ? item.withLastAccessed(seen) : item
        }
        protected = result.protected
        dockerStatus = result.status
        worktrees = result.worktrees
        blocked = result.blocked
        selection.formIntersection(Set(items.map(\.id)).subtracting(blocked.keys))
        regrowth = Dictionary(items.compactMap { item in
            Cleanup.regrowth(of: item.id, bytes: item.sizeBytes, in: result.cleanups).map { (item.id, $0) }
        }, uniquingKeysWith: { a, _ in a })
        totalBytes = result.total
        scannedRules = rules
        scanTask = nil
        scanning = false
        showRequestedItem()
    }

    // MARK: Safety checks before acting

    static let codeCategories: Set<ItemCategory> = [.codeTranscripts, .codeDebug]
    static let desktopFolders = [NSHomeDirectory() + "/Library/Application Support/Claude",
                                 NSHomeDirectory() + "/Library/Logs/Claude"]

    var claudeDesktopRunning: Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.anthropic.claudefordesktop" || $0.localizedName == "Claude"
        }
    }

    /// Off the main thread: it asks `pgrep`.
    private func claudeCodeRunning() async -> Bool {
        await Task.detached { Shell.isClaudeCodeRunning() }.value
    }

    func blockingReason(for chosen: [CleanupItem]) async -> String? {
        let touchesDesktop = chosen.contains { item in
            item.paths.contains { p in Self.desktopFolders.contains { p.hasPrefix($0) } }
        }
        if touchesDesktop && claudeDesktopRunning {
            return "Claude Desktop is running. Quit it fully (Claude menu, Quit Claude), then try again. Its VM, caches and logs are in use while it runs."
        }
        if chosen.contains(where: { Self.codeCategories.contains($0.category) }) {
            if await claudeCodeRunning() {
                return "A Claude Code session appears to be running (in a terminal or inside Claude Desktop). Close it, then try again."
            }
        }
        return nil
    }

    private nonisolated static func blockedItems(_ all: [CleanupItem], desktop: Bool) -> [String: String] {
        let developer = DeveloperScanner()
        let xcode = Shell.isRunning(processNamed: "Xcode") || Shell.isRunning(processNamed: "xcodebuild")
        let code = Shell.isClaudeCodeRunning()
        let folders = [NSHomeDirectory() + "/Library/Application Support/Claude", NSHomeDirectory() + "/Library/Logs/Claude"]
        let install = Shell.isInstallRunning()
        var out: [String: String] = [:]
        for item in all {
            if desktop && item.paths.contains(where: { p in folders.contains { p.hasPrefix($0) } }) {
                out[item.id] = "Claude Desktop is running. Quit it to remove this."
            } else if code && (item.category == .codeTranscripts || item.category == .codeDebug) {
                out[item.id] = "Claude Code is running. Close it to remove this."
            } else if [.simulator, .simulatorCache, .xcodeData, .packageCache].contains(item.category) {
                out[item.id] = developer.refusal(for: item, xcodeRunning: xcode, installRunning: install)
            }
        }
        return out
    }

    func fail(_ message: String) { toast = Toast(message: message, isError: true, stays: true) }

    // MARK: Actions

    func deleteSelected() async {
        let chosen = selectedItems
        if let reason = await blockingReason(for: chosen) { fail(reason); return }
        await perform("Delete", chosen) { cleaner, valid in cleaner.delete(valid) }
    }

    func moveSelected(to destination: URL) async {
        let chosen = selectedItems
        if let reason = await blockingReason(for: chosen) { fail(reason); return }
        let path = destination.path
        await perform("Move to backup", chosen) { cleaner, valid in
            try cleaner.moveToBackup(valid, destination: path)
        }
    }

    func cancel() {
        cancelFlag.set()
        log.append("Cancelling\u{2026}")
    }

    private func perform(_ action: String, _ chosen: [CleanupItem],
                         _ work: @escaping @Sendable (Cleaner, [CleanupItem]) throws -> ActionReport) async {
        guard !chosen.isEmpty, !scanning, !working else { return }
        let rules = self.rules
        working = true
        progress = nil
        cancelFlag = CancelFlag()
        let flag = cancelFlag
        log = ["\(action): \(chosen.count) item(s), \(Format.bytes(chosen.reduce(0) { $0 + $1.sizeBytes }))"]
        let home = NSHomeDirectory()
        let before = FileStats.freeSpace(at: home)
        let outcome: Result<ActionReport, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
            let cleaner = Cleaner()
            cleaner.log = { line in Task { @MainActor in self?.log.append(line) } }
            cleaner.isCancelled = { flag.isSet }
            var shown = -1
            cleaner.progress = { done, total in
                let percent = total > 0 ? Int(done * 100 / total) : 0
                guard percent != shown else { return }
                shown = percent
                Task { @MainActor in self?.progress = Double(percent) / 100 }
            }
            // Re-check now: act only on items that are still offered, unchanged, under the same rules.
            cleaner.log("Re-checking the selection against your disk\u{2026}")
            let fresh = Rescan.current(for: chosen, rules: rules)
            let current = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let valid = chosen.filter { c in
                guard let f = current[c.id] else { return false }
                return f.paths == c.paths && f.safety == c.safety && f.kind == c.kind
            }
            let validIDs = Set(valid.map(\.id))
            let changed = chosen.filter { !validIDs.contains($0.id) }
            return Result<ActionReport, Error> {
                var report: ActionReport = valid.isEmpty ? ActionReport() : try work(cleaner, valid)
                let done = Set(report.completed)
                Cleanup.record(chosen.filter { done.contains($0.id) }.map {
                    Cleanup(date: Date(), itemID: $0.id, title: $0.title, bytes: $0.sizeBytes, action: action)
                }, to: Cleanup.file())
                for c in changed {
                    report.failures.append((c.id, "\(c.title): changed since the scan (used again, or no longer qualifies), so it was left alone."))
                }
                return report
            }
        }.value
        let after = FileStats.freeSpace(at: home)
        working = false
        progress = nil
        var needsScan = true
        switch outcome {
        case .failure(let error):
            fail(String(describing: error))
        case .success(let r):
            let done = Set(r.completed)
            let recovered = max(0, after - before)
            var lines = ["\(action): \(r.completed.count) item(s), \(Format.bytes(r.bytesRemoved)). \(Format.bytes(recovered)) more free."]
            if recovered < r.bytesRemoved / 2 { lines.append("macOS has not released all the space yet.") }
            let movedSessionData = chosen.contains { $0.category == .sessionData && done.contains($0.id) }
            if movedSessionData {
                lines.append("Your Cowork session data is now only on the backup drive. Once Claude has downloaded its VM again, quit Claude and follow RESTORE.txt in the backup folder.")
            }
            if !r.failures.isEmpty {
                lines.append("Not completed, originals left in place:")
                lines += r.failures.prefix(5).map(\.message)
                if r.failures.count > 5 { lines.append("and \(r.failures.count - 5) more.") }
            }
            toast = Toast(message: lines.joined(separator: "\n"), isError: !r.failures.isEmpty,
                          stays: !r.failures.isEmpty || movedSessionData, folder: r.backupFolder)
            selection.subtract(done)
            // Drop them now: the full rescan takes a while, and they must not be offered again meanwhile.
            let left = Rescan.remaining(items, after: done)
            let kept = Set(left.map(\.id))
            removed = items.filter { !kept.contains($0.id) }
            items = left
            if !removed.isEmpty { cleared += 1 }
            // A failure means the list is out of date, and Docker items share layers, so their sizes change.
            let docker: Set<ItemCategory> = [.dockerImages, .dockerVolumes, .dockerBuildCache]
            needsScan = !r.failures.isEmpty || removed.contains { docker.contains($0.category) }
        }
        // A scan that started during the action has old figures, so let it end and then scan afresh.
        guard needsScan || scanTask != nil else { return }
        await scanTask?.value
        await scan()
    }

    // MARK: Restore

    func restoreBlockingReason(for set: BackupSet) async -> String? {
        let home = NSHomeDirectory()
        if set.files.contains(where: { p in Self.desktopFolders.contains { p.hasPrefix($0) } }) && claudeDesktopRunning {
            return "Claude Desktop is running. Quit it fully (Claude menu, Quit Claude), then try again. Restoring into its folders while it runs could corrupt them."
        }
        if set.files.contains(where: { $0.hasPrefix(home + "/.claude") }), await claudeCodeRunning() {
            return "A Claude Code session appears to be running (in a terminal or inside Claude Desktop). Close it, then try again."
        }
        return nil
    }

    /// Restores one backup. Returns nil when it could not start; the reason is in `errorMessage`.
    func restore(_ set: BackupSet) async -> RestoreReport? {
        if let reason = await restoreBlockingReason(for: set) { fail(reason); return nil }
        guard !working, !scanning else { return nil }
        working = true
        log = ["Restore: \(set.itemCount) item(s) from \(set.folder)"]
        let outcome: Result<RestoreReport, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
            let restorer = Restorer()
            restorer.log = { line in Task { @MainActor in self?.log.append(line) } }
            return Result { try restorer.restore(set) }
        }.value
        working = false
        defer { Task { await scan() } }
        switch outcome {
        case .failure(let error): fail(String(describing: error)); return nil
        case .success(let report): return report
        }
    }

    func chooseRestoreFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        panel.prompt = "Look Here"
        panel.message = "Choose the drive (or its DiskTidyBackup folder) that holds the backup."
        return panel.runModal() == .OK ? panel.url : nil
    }

    func chooseBackupFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        panel.prompt = "Back Up Here"
        panel.message = "Choose an external drive. Everything is copied there and checked byte for byte before anything is removed from your Mac."
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// Set from the window, read by the thread doing the copying.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
