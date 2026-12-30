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
    var items: [CleanupItem] = [] { didSet { rebuildDerived() } }
    var page: Page? = .overview
    /// Item ids that have grown back since you cleared them, with the sentence to show.
    var regrowth: [String: String] = [:]
    /// The item a notification or growth row asked to see; the list scrolls to it.
    var focusID: String?
    @ObservationIgnored private var requestedID: String?
    var protected: [ProtectedSummary] = []
    /// Report only. Never selectable, and never passed to any action.
    var worktrees: [WorktreeReport] = []
    /// Report only. Dormant build folders inside inactive repositories.
    var dormantArtifacts: [DormantArtifact] = []
    /// Live Colima VM profile status (measured, never offered for deletion; supports non-destructive trim).
    var colimaProfiles: [ColimaProfileStatus] = []
    /// APFS volume breakdown including purgeable space and local snapshots.
    var diskSpace: DiskSpaceInfo?
    /// Detected Docker runtime for accurate start instructions.
    var containerRuntime: ContainerRuntime = .colima
    /// Recorded cleanup history (last 365 days), newest first.
    var cleanupHistory: [Cleanup] = []
    /// Offline index of items moved to external backup drives.
    var archiveRecords: [ArchiveRecord] = []
    /// Folder currently open in the read-only Folder Breakdown sheet.
    var breakdownPath: String?
    var selection: Set<String> = []
    var scanning = false
    /// Called directly when items are removed so folder monitor updates even if the window closes.
    @ObservationIgnored var onItemsRemoved: (([CleanupItem]) -> Void)?
    var working = false
    var dockerStatus: DockerScanner.Status = .notInstalled
    var log: [String] = []
    var rules = TranscriptRules.load() { didSet { rules.save() } }
    var preferences = AppPreferences.load() { didSet { preferences.save(); rebuildDerived() } }
    var showRestore = false
    var toast: Toast?
    /// Items that cannot be removed right now, with the reason. Checked again when acting.
    var blocked: [String: String] = [:] { didSet { rebuildDerived() } }
    var totalBytes: Int64 = 0
    /// Shown while looking for an item that is not in the list yet.
    var finding = false
    /// How far a move or restore has got, 0 to 1.
    var progress: Double?
    /// Live byte progress for ProgressSheet ("4.2 GB of 9.0 GB").
    var progressBytes: (done: Int64, total: Int64)?
    /// Timestamp when the current transfer started, for speed and ETA.
    var transferStartedAt: Date?
    @ObservationIgnored private var cancelFlag = CancelFlag()
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var scannedRules: TranscriptRules?
    @ObservationIgnored private var scannedCodeRoots: [String]?
    /// Earliest access date seen per item this session, so a rescan never makes old items look recently used.
    @ObservationIgnored private var firstSeenAccess: [String: Date] = [:]

    // Cached derived views, recomputed only when `items`, `blocked` or `preferences` changes.
    private(set) var sortedItems: [CleanupItem] = []
    private(set) var visibleItems: [CleanupItem] = []
    private(set) var ignoredItems: [CleanupItem] = []
    private(set) var safeItems: [CleanupItem] = []
    private var itemsByArea: [Area: [CleanupItem]] = [:]
    private var groupsByArea: [Area: [CategoryGroup]] = [:]

    private func rebuildDerived() {
        sortedItems = items.sorted { $0.sizeBytes > $1.sizeBytes }
        let ignored = preferences.ignoredIDs
        visibleItems = sortedItems.filter { !ignored.contains($0.id) }
        ignoredItems = sortedItems.filter { ignored.contains($0.id) }
        safeItems = visibleItems.filter { $0.safety == .safe && blocked[$0.id] == nil }
        var byArea: [Area: [CleanupItem]] = [:]
        var groups: [Area: [CategoryGroup]] = [:]
        for area in Area.allCases {
            let areaItems = visibleItems.filter { area.categories.contains($0.category) }
            byArea[area] = areaItems
            groups[area] = Dictionary(grouping: areaItems, by: \.category)
                .map { CategoryGroup(category: $0.key, items: $0.value) }
                .sorted { $0.bytes > $1.bytes }
        }
        itemsByArea = byArea
        groupsByArea = groups
    }

    func toggleIgnore(_ id: String) {
        if preferences.ignoredIDs.contains(id) {
            preferences.ignoredIDs.remove(id)
        } else {
            preferences.ignoredIDs.insert(id)
            selection.remove(id)
        }
    }

    // MARK: Derived

    func items(in area: Area) -> [CleanupItem] { itemsByArea[area] ?? [] }

    func groups(in area: Area) -> [CategoryGroup] { groupsByArea[area] ?? [] }

    var selectedItems: [CleanupItem] { sortedItems.filter { selection.contains($0.id) } }
    var selectedBytes: Int64 { selectedItems.reduce(0) { $0 + $1.sizeBytes } }
    var backupEligibleBytes: Int64 {
        visibleItems.filter { ($0.safety == .moveOnly || $0.safety == .backupFirst) && $0.canBackUp && blocked[$0.id] == nil }
            .reduce(0) { $0 + $1.sizeBytes }
    }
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

    nonisolated static let areaPrefix = "area:"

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

    /// Only one scan runs at a time. A second caller waits for it, and scans again only if the rules or code roots changed.
    func scan() async {
        if let running = scanTask {
            await running.value
            if scannedRules != rules || scannedCodeRoots != preferences.codeRoots { await scan() }
            return
        }
        let task = Task { await performScan() }
        scanTask = task
        await task.value
    }

    private func performScan() async {
        scanning = true
        let rules = self.rules
        let codeRoots = self.preferences.codeRoots
        let desktop = claudeDesktopRunning

        enum Slice: Sendable {
            case claude([CleanupItem], [ProtectedSummary], [WorktreeReport])
            case docker(DockerScanner.Status, ContainerRuntime, [CleanupItem])
            case simulators([CleanupItem])
            case runtimes([CleanupItem])
            case xcode([CleanupItem])
            case caches([CleanupItem])
            case colima([CleanupItem], [ColimaProfileStatus])
            case dormant([DormantArtifact])
            case meta([Cleanup], [ArchiveRecord], DiskSpaceInfo)
        }

        var bucket: [String: [CleanupItem]] = [:]
        var cleanups: [Cleanup] = []
        AppLog.scan.info("Starting concurrent disk scan")

        await withTaskGroup(of: Slice.self) { group in
            group.addTask(priority: .userInitiated) {
                let scanner = ClaudeScanner(rules: rules)
                let claude = scanner.scan()
                // After the item scan, so reading transcripts here cannot change the dates measured above.
                let worktrees = scanner.scanWorktrees(codeRoots: codeRoots)
                return .claude(claude.items, claude.protected, worktrees)
            }
            group.addTask(priority: .userInitiated) {
                let runtime = ContainerRuntime.detect()
                let docker = DockerScanner()
                let status = docker.status()
                return .docker(status, runtime, status == .ready ? docker.scan() : [])
            }
            group.addTask(priority: .userInitiated) {
                let dev = DeveloperScanner()
                return .simulators(dev.scanSimulators() + dev.scanUnavailableSimulators())
            }
            group.addTask(priority: .userInitiated) { .runtimes(DeveloperScanner().scanSimulatorRuntimes()) }
            group.addTask(priority: .userInitiated) { .xcode(DeveloperScanner().scanXcode()) }
            group.addTask(priority: .userInitiated) {
                let dev = DeveloperScanner()
                return .caches(dev.scanPackageCaches() + dev.scanEditorCaches() + dev.scanAICaches())
            }
            group.addTask(priority: .userInitiated) {
                let disks = DeveloperScanner().scanColimaDisks()
                let profiles = SystemStorage.colimaProfiles()
                return .colima(disks, profiles)
            }
            group.addTask(priority: .utility) {
                .dormant(SystemStorage.scanDormantArtifacts(codeRoots: codeRoots))
            }
            group.addTask(priority: .userInitiated) {
                .meta(Cleanup.load(Cleanup.file()), ArchiveIndex.load(), SystemStorage.diskSpace())
            }

            for await slice in group {
                switch slice {
                case .claude(let cItems, let cProt, let wt):
                    bucket["claude"] = cItems
                    protected = cProt
                    worktrees = wt
                case .docker(let status, let runtime, let dItems):
                    dockerStatus = status
                    containerRuntime = runtime
                    bucket["docker"] = dItems
                case .simulators(let sItems): bucket["simulators"] = sItems
                case .runtimes(let rItems): bucket["runtimes"] = rItems
                case .xcode(let xItems): bucket["xcode"] = xItems
                case .caches(let pItems): bucket["caches"] = pItems
                case .colima(let colItems, let profiles):
                    bucket["colima"] = colItems
                    colimaProfiles = profiles
                case .dormant(let d):
                    dormantArtifacts = d
                case .meta(let c, let archives, let space):
                    cleanups = c
                    cleanupHistory = c.sorted { $0.date > $1.date }
                    archiveRecords = archives
                    diskSpace = space
                    totalBytes = space.totalBytes
                }
                let combined = bucket.values.flatMap { $0 }
                applyItems(combined, cleanups: cleanups)
            }
        }

        let finalItems = items
        AppLog.scan.info("Scan finished: \(finalItems.count, privacy: .public) items")
        let finalBlocked = await Task.detached(priority: .userInitiated) {
            Self.blockedItems(finalItems, desktop: desktop)
        }.value
        blocked = finalBlocked
        selection.formIntersection(Set(visibleItems.map(\.id)).subtracting(blocked.keys))
        scannedRules = rules
        scannedCodeRoots = codeRoots
        scanTask = nil
        scanning = false
        showRequestedItem()
    }

    private func applyItems(_ raw: [CleanupItem], cleanups: [Cleanup]) {
        items = raw.map { item in
            guard let seen = firstSeenAccess[item.id] else {
                if let a = item.lastAccessed { firstSeenAccess[item.id] = a }
                return item
            }
            return (item.lastAccessed ?? .distantFuture) > seen ? item.withLastAccessed(seen) : item
        }
        regrowth = Dictionary(items.compactMap { item in
            Cleanup.regrowth(of: item.id, familyKey: item.familyKey, bytes: item.sizeBytes, in: cleanups).map { (item.id, $0) }
        }, uniquingKeysWith: { a, _ in a })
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
        let dockerBuild = all.contains { $0.category == .dockerBuildCache } && Shell.isDockerBuildRunning()
        var out: [String: String] = [:]
        for item in all {
            if desktop && item.paths.contains(where: { p in folders.contains { p == $0 || p.hasPrefix($0 + "/") } }) {
                out[item.id] = "Claude Desktop is running. Quit it to remove this."
            } else if code && (item.category == .codeTranscripts || item.category == .codeDebug) {
                out[item.id] = "Claude Code is running. Close it to remove this."
            } else if item.category == .dockerBuildCache && dockerBuild {
                out[item.id] = "A Docker build is running. Try again when it has finished."
            } else if [.simulator, .simulatorCache, .simulatorRuntime, .xcodeData, .packageCache, .editorCache].contains(item.category) {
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
        progressBytes = nil
        transferStartedAt = Date()
        cancelFlag = CancelFlag()
        let flag = cancelFlag
        log = ["\(action): \(chosen.count) item(s), \(Format.bytes(chosen.reduce(0) { $0 + $1.sizeBytes }))"]
        let home = NSHomeDirectory()
        let before = FileStats.freeSpace(at: home)
        let outcome: Result<ActionReport, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
            let cleaner = Cleaner()
            cleaner.log = { line in Task { @MainActor in self?.log.append(line) } }
            cleaner.isCancelled = { flag.isSet }
            cleaner.claudeDesktopRunning = { Self.isClaudeDesktopRunningSync() }
            var shown = -1
            cleaner.progress = { done, total in
                let percent = total > 0 ? Int(done * 100 / total) : 0
                guard percent != shown else { return }
                shown = percent
                Task { @MainActor in
                    self?.progress = Double(percent) / 100
                    self?.progressBytes = (done, total)
                }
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
                    Cleanup(date: Date(), itemID: $0.id, familyKey: $0.familyKey, title: $0.title, bytes: $0.sizeBytes,
                            action: action, backupFolder: report.backupFolder)
                }, to: Cleanup.file())
                if let folder = report.backupFolder, let set = Restorer.findBackups(in: (folder as NSString).deletingLastPathComponent).first(where: { $0.folder == folder }) {
                    let drivePath = ((folder as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
                    let driveName = (drivePath as NSString).lastPathComponent
                    _ = ArchiveIndex.record(from: set, driveName: driveName, drivePath: drivePath)
                }
                for c in changed {
                    report.failures.append((c.id, "\(c.title): changed since the scan (used again, or no longer qualifies), so it was left alone."))
                }
                return report
            }
        }.value
        let after = FileStats.freeSpace(at: home)
        working = false
        progress = nil
        progressBytes = nil
        transferStartedAt = nil
        cleanupHistory = await Task.detached { Cleanup.load(Cleanup.file()) }.value.sorted { $0.date > $1.date }
        archiveRecords = await Task.detached { ArchiveIndex.load() }.value
        AppLog.clean.info("\(action, privacy: .public) finished")
        var needsScan = true
        switch outcome {
        case .failure(let error):
            fail(String(describing: error))
        case .success(let r):
            let done = Set(r.completed)
            let recovered = max(0, after - before)
            var lines = ["\(action): \(r.completed.count) item(s), \(Format.bytes(r.bytesRemoved)). \(Format.bytes(recovered)) more free."]
            if recovered < r.bytesRemoved / 2 {
                if let count = diskSpace?.localSnapshots.count, count > 0 {
                    lines.append("macOS has \(count) local APFS snapshot\(count == 1 ? "" : "s") holding deleted blocks until thinned.")
                } else {
                    lines.append("macOS has not released all the space yet.")
                }
            }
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
            let removed = items.filter { !kept.contains($0.id) }
            items = left
            if !removed.isEmpty { onItemsRemoved?(removed) }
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

    /// Non-destructive: trims unused blocks inside running Colima VMs so macOS gets the space back.
    func trimColimaNow() async {
        guard !working else { return }
        working = true
        log = ["Trimming running Colima virtual machines\u{2026}"]
        let before = FileStats.freeSpace(at: NSHomeDirectory())
        let result = await Task.detached(priority: .userInitiated) { [weak self] in
            let cleaner = Cleaner()
            cleaner.log = { line in Task { @MainActor in self?.log.append(line) } }
            let trimmed = cleaner.trimColimaDetailed()
            let profiles = SystemStorage.colimaProfiles()
            let refreshed = Monitor.refreshColimaDisks(in: Monitor.historyFile())
            return (trimmed, profiles, refreshed)
        }.value
        let after = FileStats.freeSpace(at: NSHomeDirectory())
        working = false
        colimaProfiles = result.1
        if result.0.ok {
            let reported = max(result.0.bytes, max(0, after - before))
            if reported > 0 {
                let record = Cleanup(date: Date(), itemID: "colima:trim", title: "Colima disk trim",
                                     bytes: reported, action: "Trim")
                await Task.detached { Cleanup.record([record], to: Cleanup.file()) }.value
                cleanupHistory = await Task.detached { Cleanup.load(Cleanup.file()) }.value.sorted { $0.date > $1.date }
                AppLog.clean.info("Colima trim finished: \(reported, privacy: .public) bytes")
            }
            toast = Toast(message: reported > 0
                ? "Trimmed Colima: \(Format.bytes(reported)) returned to macOS."
                : "Trimmed Colima: no extra free blocks to return.")
        } else {
            fail("Could not trim Colima. Check that Colima is running.")
        }
    }

    /// Explicitly requested by the user: asks macOS to thin local APFS snapshots.
    func thinLocalSnapshots() async {
        guard !working else { return }
        working = true
        log = ["Asking macOS to thin local APFS snapshots\u{2026}"]
        let before = FileStats.freeSpace(at: NSHomeDirectory())
        let outcome = await Task.detached(priority: .userInitiated) {
            let res = SystemStorage.thinLocalSnapshots()
            let space = SystemStorage.diskSpace()
            return (res, space)
        }.value
        let after = FileStats.freeSpace(at: NSHomeDirectory())
        working = false
        diskSpace = outcome.1
        if outcome.0.ok {
            let freed = max(0, after - before)
            toast = Toast(message: freed > 0
                ? "Thinned local snapshots: \(Format.bytes(freed)) more free."
                : "Asked macOS to thin local snapshots. Remaining snapshots: \(outcome.1.localSnapshots.count).")
        } else {
            fail("Could not thin local snapshots: \(outcome.0.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    /// Verifies SHA-256 checksums of a backup set without modifying anything.
    func verifyBackup(_ set: BackupSet) async -> VerifyReport? {
        guard !working else { return nil }
        working = true
        cancelFlag = CancelFlag()
        let flag = cancelFlag
        log = ["Verifying backup \(set.folder)\u{2026}"]
        let report = await Task.detached(priority: .userInitiated) {
            let restorer = Restorer()
            restorer.isCancelled = { flag.isSet }
            return restorer.verify(set)
        }.value
        working = false
        return report
    }

    /// Restores one backup. Returns nil when it could not start; the reason is in `toast`.
    func restore(_ set: BackupSet) async -> RestoreReport? {
        if let reason = await restoreBlockingReason(for: set) { fail(reason); return nil }
        guard !working, !scanning else { return nil }
        working = true
        progress = nil
        progressBytes = nil
        transferStartedAt = Date()
        cancelFlag = CancelFlag()
        let flag = cancelFlag
        log = ["Restore: \(set.itemCount) item(s) from \(set.folder)"]
        let outcome: Result<RestoreReport, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
            let restorer = Restorer()
            restorer.log = { line in Task { @MainActor in self?.log.append(line) } }
            restorer.isCancelled = { flag.isSet }
            restorer.claudeDesktopRunning = { Self.isClaudeDesktopRunningSync() }
            var shown = -1
            restorer.progress = { done, total in
                let percent = total > 0 ? Int(done * 100 / total) : 0
                guard percent != shown else { return }
                shown = percent
                Task { @MainActor in
                    self?.progress = Double(percent) / 100
                    self?.progressBytes = (done, total)
                }
            }
            return Result { try restorer.restore(set) }
        }.value
        working = false
        progress = nil
        progressBytes = nil
        transferStartedAt = nil
        defer { Task { await scan() } }
        switch outcome {
        case .failure(let error): fail(String(describing: error)); return nil
        case .success(let report): return report
        }
    }

    private nonisolated static func isClaudeDesktopRunningSync() -> Bool {
        let workspaceRunning = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.anthropic.claudefordesktop" || $0.localizedName == "Claude"
        }
        return workspaceRunning || Shell.isRunning(processNamed: "Claude")
    }

    func refreshArchiveIndex() async {
        archiveRecords = await Task.detached { ArchiveIndex.load() }.value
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
