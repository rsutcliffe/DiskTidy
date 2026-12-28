import AppKit
import Charts
import DiskTidyCore
import SwiftUI

enum Page: Hashable {
    case overview, area(Area), worktrees
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(MonitorModel.self) private var monitor
    @State private var confirmDelete = false

    var body: some View {
        @Bindable var model = model
        return NavigationSplitView {
            Sidebar(page: $model.page)
                .navigationSplitViewColumnWidth(min: 200, ideal: 220)
        } detail: {
            VStack(spacing: 0) {
                if model.finding {
                    HStack { ProgressView().controlSize(.small); Text("Finding that item\u{2026}") }
                        .frame(maxWidth: .infinity).padding(8).background(.quaternary.opacity(0.5))
                }
                switch model.page ?? .overview {
                case .overview: OverviewPage(confirmDelete: $confirmDelete)
                case .area(let area): AreaPage(area: area)
                case .worktrees: WorktreePage()
                }
                if model.page != .worktrees {
                    Divider()
                    ActionBar(confirmDelete: $confirmDelete)
                }
            }
        }
        .task { await model.scan() }
        .onChange(of: model.cleared) { Task { await monitor.forget(model.removed) } }
        .sheet(isPresented: $confirmDelete) { DeleteSheet().environment(model) }
        .overlay {
            if model.working {
                ZStack {
                    Rectangle().fill(.black.opacity(0.25)).ignoresSafeArea()
                    ProgressSheet()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .shadow(radius: 20)
                }
            }
        }
        .toast()
    }
}

// MARK: Delete confirmation

/// One row per kind of cost, so it stays the same height however much is ticked.
struct DeleteSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let chosen = model.selectedItems
        VStack(alignment: .leading, spacing: 10) {
            Text("Delete \(chosen.count) item\(chosen.count == 1 ? "" : "s"), \(Format.bytes(model.selectedBytes))?")
                .font(.headline)
            ForEach(DeleteCost.allCases, id: \.self) { cost in
                let items = chosen.filter { DeleteCost($0) == cost }
                if !items.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(cost.title).fontWeight(.medium)
                            Spacer()
                            Text(Format.bytes(items.reduce(0) { $0 + $1.sizeBytes })).monospacedDigit()
                        }
                        Text(Set(items.map(\.category.title)).sorted().joined(separator: ", ") + ". " + cost.cost)
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Divider()
            Text("Deleting is permanent. Each sidebar page shows why its items can go.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Delete \(Format.bytes(model.selectedBytes))", role: .destructive) {
                    dismiss()
                    Task { await model.deleteSelected() }
                }
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

// MARK: Sidebar

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @Binding var page: Page?
    @State private var showRules = false

    var body: some View {
        List(selection: $page) {
            Label("Overview", systemImage: "gauge.with.dots.needle.33percent").tag(Page.overview)
            ForEach(Area.allCases, id: \.self) { area in
                row(area.rawValue, area.categories[0].symbol, model.items(in: area).reduce(0) { $0 + $1.sizeBytes })
                    .tag(Page.area(area))
            }
            row("Worktrees", "arrow.triangle.branch", model.worktrees.reduce(0) { $0 + $1.sizeBytes })
                .tag(Page.worktrees)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                if model.scanning {
                    HStack { ProgressView().controlSize(.small); Text("Scanning\u{2026}").foregroundStyle(.secondary) }
                }
                Button { Task { await model.scan() } } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                    .disabled(model.scanning || model.working)
                Button { model.showRestore = true } label: { Label("Restore a backup\u{2026}", systemImage: "arrow.uturn.backward") }
                    .disabled(model.scanning || model.working)
                Button { showRules = true } label: { Label("Transcript rules\u{2026}", systemImage: "slider.horizontal.3") }
                    .popover(isPresented: $showRules) { RulesPopover().environment(model) }
            }
            .buttonStyle(.plain)
            .padding(12)
        }
        .sheet(isPresented: Bindable(model).showRestore) { RestoreSheet().environment(model) }
    }

    private func row(_ title: String, _ symbol: String, _ bytes: Int64) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            if bytes > 0 { Text(Format.bytes(bytes)).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
        }
    }
}

// MARK: Pages

struct OverviewPage: View {
    @Environment(AppModel.self) private var model
    @Environment(MonitorModel.self) private var monitor
    @Binding var confirmDelete: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                hero
                if model.safeItems.isEmpty {
                    Text(model.scanning ? "Looking for safe items\u{2026}" : "No safe items to remove right now.")
                        .foregroundStyle(.secondary)
                } else {
                    Button("Clean up \(Format.bytes(model.safeItems.reduce(0) { $0 + $1.sizeBytes })) of safe items\u{2026}") {
                        model.selectAllSafe()
                        confirmDelete = true
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(model.scanning || model.working)
                }
                if model.dockerStatus == .notRunning { DockerStatusLine(status: model.dockerStatus) }
                GrowthSection()
                let check = model.items.filter { $0.safety == .checkFirst && $0.sizeBytes > 1 << 30 && model.blocked[$0.id] == nil }
                    .sorted { $0.sizeBytes > $1.sizeBytes }
                if !check.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Worth checking").font(.headline)
                        ForEach(check) { item in
                            ItemRow(item: item, isOn: model.binding(for: item.id))
                            Divider()
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private var free: Int64 { monitor.free }

    private var hero: some View {
        HStack(alignment: .bottom, spacing: 30) {
            VStack(alignment: .leading, spacing: 4) {
                Text(Format.bytes(free)).font(.system(size: 40, weight: .bold)).monospacedDigit()
                let total = model.totalBytes
                Text("free of \(Format.bytes(total))").foregroundStyle(.secondary)
                ProgressView(value: Double(max(total - free, 0)), total: Double(max(total, 1)))
                    .tint(free < Monitor.lowFree ? .red : .accentColor)
                    .frame(width: 240)
                    .accessibilityLabel("Disk space used")
            }
            if monitor.history.count > 1 {
                Chart(monitor.history, id: \.date) {
                    LineMark(x: .value("Time", $0.date), y: .value("Free GB", Double($0.free) / 1e9))
                }
                .chartXAxis(.hidden)
                .frame(height: 70)
                .accessibilityLabel("Free space over time")
            } else {
                Text("The free space trend appears after the second hourly check.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(18)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct AreaPage: View {
    @Environment(AppModel.self) private var model
    let area: Area

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(area.rawValue).font(.title2.weight(.semibold))
                if area == .docker { DockerStatusLine(status: model.dockerStatus) }
                if area == .claude && model.protectedCount > 0 {
                    Text("Kept by your rules: \(model.protectedCount) sessions, \(Format.bytes(model.protectedBytes))")
                        .font(.caption).foregroundStyle(.secondary)
                        .help(model.protected.map { "\($0.reason): \($0.count) (\(Format.bytes($0.bytes)))" }.joined(separator: "\n"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .top], 20)
            if model.items(in: area).isEmpty {
                ContentUnavailableView(model.scanning ? "Scanning\u{2026}" : "Nothing to tidy",
                                       systemImage: model.scanning ? "magnifyingglass" : "sparkles")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(model.groups(in: area)) { group in
                            Section {
                                ForEach(group.items) { ItemRow(item: $0, isOn: model.binding(for: $0.id)).id($0.id) }
                            } header: {
                                GroupHeader(group: group)
                            }
                        }
                    }
                    .listStyle(.inset)
                    .task(id: model.focusID) {
                        guard let id = model.focusID else { return }
                        // The list needs a moment to lay out after a page change.
                        try? await Task.sleep(for: .milliseconds(200))
                        proxy.scrollTo(id, anchor: .center)
                        model.focusID = nil   // so that asking for the same item again scrolls again
                    }
                }
            }
        }
    }
}

struct WorktreePage: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Worktrees").font(.title2.weight(.semibold)).padding([.horizontal, .top], 20)
            Text("Report only. Disk Tidy never removes these.").foregroundStyle(.secondary).padding(.horizontal, 20)
            List(model.worktrees) { WorktreeRow(report: $0) }.listStyle(.inset)
        }
    }
}

struct DockerStatusLine: View {
    let status: DockerScanner.Status
    var body: some View {
        switch status {
        case .ready:
            Label("Docker included", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
        case .notRunning:
            Label("Start Colima (colima start) and rescan to include Docker images and volumes",
                  systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
        case .notInstalled:
            Label("Docker not found", systemImage: "minus.circle").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// A worktree has no checkbox: Disk Tidy only reports it. Remove it with `git worktree remove`
/// once the state shown here says nothing would be lost.
struct WorktreeRow: View {
    let report: WorktreeReport

    private var color: Color {
        switch report.state {
        case .clean: return .green
        case .unsaved: return .orange
        case .unknown: return .secondary
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.triangle.branch").font(.title3).foregroundStyle(color).frame(width: 24)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text("\(report.project) \u{203A} \(report.name)").font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(report.state.label)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(color.opacity(0.18), in: Capsule())
                        .foregroundStyle(color)
                }
                if let b = report.branch { Text("Branch: \(b)").font(.callout) }
                Text(report.detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(report.path).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            Spacer(minLength: 16)
            VStack(alignment: .trailing, spacing: 6) {
                Text(Format.bytes(report.sizeBytes)).font(.title3.weight(.semibold)).monospacedDigit()
                if let m = report.lastModified {
                    Text("Changed " + Format.relative(m)).font(.caption).foregroundStyle(.secondary)
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: report.path)])
                }
                .buttonStyle(.link).font(.caption)
            }
            .frame(width: 180, alignment: .trailing)
        }
        .padding(.vertical, 6)
    }
}

struct GroupHeader: View {
    @Environment(AppModel.self) private var model
    let group: CategoryGroup

    var body: some View {
        HStack(spacing: 8) {
            Button { model.toggleGroup(group) } label: {
                Image(systemName: symbol).font(.title3)
            }
            .buttonStyle(.plain)
            .help("Select or clear everything in this group")
            .accessibilityLabel("Select all \(group.category.title)")
            Image(systemName: group.category.symbol)
            Text(group.category.title).font(.headline)
            Text("\(group.items.count) item(s)").foregroundStyle(.secondary)
            Spacer()
            Text(Format.bytes(group.bytes)).font(.headline).monospacedDigit()
        }
        .padding(.vertical, 4)
    }

    private var symbol: String {
        switch model.state(of: group) {
        case .none: return "square"
        case .some: return "minus.square.fill"
        case .all: return "checkmark.square.fill"
        }
    }
}

enum SafetyStyle {
    static func color(_ s: Safety) -> Color {
        switch s {
        case .safe: return .green
        case .checkFirst: return .blue
        case .backupFirst: return .orange
        case .moveOnly: return .purple
        }
    }
    static func symbol(_ s: Safety) -> String {
        switch s {
        case .safe: return "checkmark.shield"
        case .checkFirst: return "questionmark.diamond"
        case .backupFirst: return "exclamationmark.shield"
        case .moveOnly: return "lock.shield"
        }
    }
}

struct ItemRow: View {
    @Environment(AppModel.self) private var model
    let item: CleanupItem
    @Binding var isOn: Bool

    var body: some View {
        let reason = model.blocked[item.id]
        let color = reason == nil ? SafetyStyle.color(item.safety) : .secondary
        HStack(spacing: 10) {
            Toggle("Select \(item.title)", isOn: $isOn).toggleStyle(.checkbox).labelsHidden()
                .disabled(reason != nil)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(item.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Label(reason == nil ? item.safety.label : "In use",
                          systemImage: reason == nil ? SafetyStyle.symbol(item.safety) : "pause.circle")
                        .font(.caption2.weight(.semibold)).foregroundStyle(color)
                }
                // A transcript is recognised by what it was about; everything else by why it can go.
                // The title is already on the row, so drop it from the reason.
                Text(reason?.replacingOccurrences(of: "\(item.title): ", with: "") ?? (item.category == .codeTranscripts ? item.contents : item.whySafe))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if let again = model.regrowth[item.id] {
                    Label(again, systemImage: "arrow.counterclockwise").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 16)
            VStack(alignment: .trailing, spacing: 2) {
                Text(Format.bytes(item.sizeBytes)).fontWeight(.semibold).monospacedDigit()
                Text(dateLine).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .help("\(item.contents)\n\n\(item.whySafe)\n\n\(item.location)")
        .contextMenu {
            if !item.paths.isEmpty {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(item.paths.map(URL.init(fileURLWithPath:)))
                }
            }
        }
    }

    private var dateLine: String {
        if let a = item.lastAccessed { return "Used " + Format.relative(a) }
        if let m = item.lastModified { return "Changed " + Format.relative(m) }
        return ""
    }
}

// MARK: Action bar

struct ActionBar: View {
    @Environment(AppModel.self) private var model
    @Binding var confirmDelete: Bool

    var body: some View {
        HStack(spacing: 12) {
            Text(model.selection.isEmpty
                 ? "Tick items to delete or back up"
                 : "\(model.selectedItems.count) selected, \(Format.bytes(model.selectedBytes))")
                .foregroundStyle(.secondary).monospacedDigit()
            if !model.selection.isEmpty { Button("Clear") { model.clearSelection() } }
            Spacer()
            Button {
                if let url = model.chooseBackupFolder() { Task { await model.moveSelected(to: url) } }
            } label: {
                Label("Move to Backup\u{2026}", systemImage: "externaldrive.badge.checkmark")
            }
            .disabled(model.selection.isEmpty || model.working || model.scanning || !model.selectionCanBackUp)
            .help(model.selectionCanBackUp
                  ? "Copies to a drive you choose, checks every byte, then removes from your Mac"
                  : "Simulators and Colima disks can only be deleted")
            Button(role: .destructive) { confirmDelete = true } label: {
                Label("Delete\u{2026}", systemImage: "trash")
            }
            .disabled(model.selection.isEmpty || model.working || model.scanning || model.selectionHasMoveOnly)
            .help(model.selectionHasMoveOnly
                  ? "Your selection includes data that can only be moved to a backup"
                  : "Permanently delete the selected items")
        }
        .padding(12)
    }
}

// MARK: Toast

extension View {
    /// Results of actions, bottom right. Also applied inside sheets so it shows above them.
    func toast(inRestoreSheet: Bool = false) -> some View { modifier(ToastModifier(inRestoreSheet: inRestoreSheet)) }
}

struct ToastModifier: ViewModifier {
    let inRestoreSheet: Bool
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottomTrailing) {
            // Only the front layer shows it, or it would appear twice.
            if let toast = model.toast, inRestoreSheet == model.showRestore {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    VStack(alignment: .leading, spacing: 6) {
                        Text(toast.message).fixedSize(horizontal: false, vertical: true)
                        if let folder = toast.folder {
                            Button("Show Backup in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
                            }
                        }
                    }
                    Button { model.toast = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("Close")
                }
                .padding(14)
                .frame(maxWidth: 420, alignment: .leading)
                .foregroundStyle(.white)
                .background(toast.isError ? Color(red: 0.7, green: 0.15, blue: 0.13) : Color(red: 0.08, green: 0.45, blue: 0.22),
                            in: RoundedRectangle(cornerRadius: 10))
                .shadow(radius: 10)
                .padding(16)
                .task(id: toast.id) {
                    AccessibilityNotification.Announcement(toast.message).post()
                    guard !toast.stays else { return }
                    try? await Task.sleep(for: .seconds(toast.folder == nil ? 5 : 12))
                    if !Task.isCancelled { model.toast = nil }
                }
            }
        }
    }
}

// MARK: Rules

struct RulesPopover: View {
    @Environment(AppModel.self) private var model
    @State private var rules = TranscriptRules()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Claude Code transcript protection").font(.headline)
            Stepper("Always keep the newest \(rules.keepNewest) per project", value: $rules.keepNewest, in: 0...50)
            Stepper("Never offer anything used in the last \(rules.minAgeDays) days", value: $rules.minAgeDays, in: 0...365)
            Stepper("If the project folder still exists, wait \(rules.liveProjectDays) days", value: $rules.liveProjectDays, in: 0...730)
            HStack {
                Spacer()
                Button("Apply and Rescan") {
                    model.rules = rules
                    Task { await model.scan() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.scanning)
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear { rules = model.rules }
    }
}

// MARK: Sheets

struct ProgressSheet: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { ProgressView().controlSize(.small); Text("Working…").font(.headline) }
            if let progress = model.progress {
                HStack {
                    ProgressView(value: progress).accessibilityLabel("Copying and checking")
                    Button("Cancel") { model.cancel() }
                }
            }
            Text("Large items take a while: each file is copied and then compared byte for byte.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.log.suffix(12).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 180)
        }
        .padding(20)
        .frame(width: 520)
    }
}

// MARK: Restore

struct RestoreSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var folder: URL?
    @State private var sets: [BackupSet] = []
    @State private var searched = false
    @State private var pending: BackupSet?
    @State private var chosen: Set<String> = []
    @State private var report: RestoreReport?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Restore a backup").font(.title2.weight(.semibold))
            Text("Copies what you choose from a backup back to its original location and checks every byte. Anything already at an original location is left alone, and the backup is never deleted.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Choose Drive\u{2026}") {
                    if let url = model.chooseRestoreFolder() {
                        folder = url
                        sets = Restorer.findBackups(in: url.path)
                        searched = true; report = nil
                    }
                }
                if let folder { Text(folder.path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }

            if searched && sets.isEmpty {
                Label("No Disk Tidy backups found there.", systemImage: "questionmark.folder").foregroundStyle(.secondary)
            }
            ForEach(sets) { set in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(set.date.map(Format.date) ?? (set.folder as NSString).lastPathComponent).font(.headline)
                            Text(summary(set)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Restore\u{2026}") { pending = set; chosen = Set(set.entries.map(\.id)) }
                            .disabled(model.working)
                    }
                    if pending == set { picker(set) }
                }
                .padding(10)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }

            if model.working {
                HStack { ProgressView().controlSize(.small); Text(model.log.last ?? "Working\u{2026}").font(.caption).lineLimit(1) }
            }
            if let report { RestoreOutcome(report: report) }

            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).disabled(model.working) }
        }
        .padding(20)
        .frame(width: 560)
        .toast(inRestoreSheet: true)
    }

    /// What to restore, and the confirmation.
    private func picker(_ set: BackupSet) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(set.entries, id: \.id) { entry in
                        Toggle(isOn: Binding(get: { chosen.contains(entry.id) },
                                             set: { on in if on { chosen.insert(entry.id) } else { chosen.remove(entry.id) } })) {
                            Text(entry.title).font(.caption).lineLimit(1).truncationMode(.middle).help(entry.title)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(CGFloat(set.entries.count) * 20 + 4, 150))
            Text("Files go back to their original paths. Nothing that already exists there is overwritten.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Restore \(chosen.count) item(s)") {
                    let part = set.selecting(chosen)
                    pending = nil
                    Task { report = await model.restore(part) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(chosen.isEmpty || model.working)
                Button("Cancel") { pending = nil }
            }
        }
    }

    private func summary(_ s: BackupSet) -> String {
        var parts = ["\(s.files.count) file item(s)"]
        if !s.dockerImages.isEmpty { parts.append("\(s.dockerImages.count) Docker image(s)") }
        if !s.dockerVolumes.isEmpty { parts.append("\(s.dockerVolumes.count) Docker volume(s)") }
        return parts.joined(separator: ", ")
    }
}

struct RestoreOutcome: View {
    let report: RestoreReport

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Restored \(report.restored.count) item(s), \(Format.bytes(report.bytesRestored)) of files",
                  systemImage: report.failures.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.headline).foregroundStyle(report.failures.isEmpty ? .green : .orange)
            ForEach(report.skipped, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
            ForEach(report.failures, id: \.self) { Text($0).font(.caption).foregroundStyle(.red) }
            Text("The backup is still on the drive. Rescan, and delete it yourself once you are happy.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
