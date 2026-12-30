import AppKit
import DiskTidyCore
import SwiftUI

enum Page: Hashable {
    case overview, allItems, area(Area), worktrees, history
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(MonitorModel.self) private var monitor
    @State private var confirmDelete = false
    @State private var searchText = ""
    @State private var safetyFilter: Safety?
    @State private var inspectedID: String?
    @FocusState private var searchFocused: Bool

    private var inspectedItem: CleanupItem? {
        guard let id = inspectedID else { return nil }
        return model.items.first { $0.id == id }
    }

    var body: some View {
        @Bindable var model = model
        return NavigationSplitView {
            Sidebar(page: $model.page)
                .navigationSplitViewColumnWidth(min: 205, ideal: 225)
        } detail: {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if model.finding {
                        HStack { ProgressView().controlSize(.small); Text("Finding that item\u{2026}") }
                            .frame(maxWidth: .infinity).padding(8).background(.quaternary.opacity(0.5))
                    }
                    switch model.page ?? .overview {
                    case .overview:
                        OverviewPage(confirmDelete: $confirmDelete, inspectedID: $inspectedID)
                    case .allItems:
                        AllItemsPage(searchText: $searchText, safetyFilter: $safetyFilter,
                                     inspectedID: $inspectedID, searchFocused: $searchFocused)
                    case .area(let area):
                        AreaPage(area: area, searchText: $searchText, safetyFilter: $safetyFilter,
                                 inspectedID: $inspectedID, searchFocused: $searchFocused)
                    case .worktrees:
                        WorktreePage()
                    case .history:
                        HistoryPage()
                    }
                    if model.page != .worktrees && model.page != .history {
                        Divider()
                        ActionBar(confirmDelete: $confirmDelete)
                    }
                }
                if let item = inspectedItem, model.page != .worktrees && model.page != .history {
                    Divider()
                    InspectorView(item: item)
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Button {
                    if model.page == .overview || model.page == .worktrees || model.page == .history {
                        model.page = .allItems
                    }
                    searchFocused = true
                } label: {
                    Label("Search", systemImage: "magnifyingglass")
                }
                .keyboardShortcut("f", modifiers: .command)
                .help("Search items (\u{2318}F)")

                Button {
                    Task { await model.scan() }
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.scanning || model.working)
                .help("Rescan (\u{2318}R)")

                Button {
                    if inspectedID != nil {
                        inspectedID = nil
                    } else {
                        inspectedID = model.selectedItems.first?.id ?? model.visibleItems.first?.id
                    }
                } label: {
                    Label("Inspector", systemImage: "sidebar.right")
                }
                .help("Toggle item inspector")
            }
        }
        .task { await model.scan() }
        .onAppear { monitor.beginVisible() }
        .onDisappear { monitor.endVisible() }
        .onReceive(NotificationCenter.default.publisher(for: AppDelegate.focusSearch)) { _ in
            if model.page == .overview || model.page == .worktrees || model.page == .history {
                model.page = .allItems
            }
            searchFocused = true
        }
        .sheet(isPresented: $confirmDelete) { DeleteSheet().environment(model) }
        .sheet(isPresented: Binding(get: { model.breakdownPath != nil }, set: { if !$0 { model.breakdownPath = nil } })) {
            if let path = model.breakdownPath {
                FolderBreakdownSheet(initialPath: path)
            }
        }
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
        .frame(width: 440)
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
            row("All items", "list.bullet.indent", model.visibleItems.reduce(0) { $0 + $1.sizeBytes })
                .tag(Page.allItems)
            Section("Categories") {
                ForEach(Area.allCases, id: \.self) { area in
                    row(area.rawValue, area.categories[0].symbol, model.items(in: area).reduce(0) { $0 + $1.sizeBytes })
                        .tag(Page.area(area))
                }
            }
            Section("Reports") {
                let wtBytes = model.worktrees.reduce(0) { $0 + $1.sizeBytes }
                    + model.dormantArtifacts.reduce(0) { $0 + $1.sizeBytes }
                row("Worktrees", "arrow.triangle.branch", wtBytes)
                    .tag(Page.worktrees)
                row("History", "clock.arrow.circlepath", 0)
                    .tag(Page.history)
            }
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
                SettingsLink {
                    Label("Settings\u{2026}", systemImage: "gearshape")
                }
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

// MARK: Action bar

struct ActionBar: View {
    @Environment(AppModel.self) private var model
    @Binding var confirmDelete: Bool
    @State private var externalDrives = ExternalDrives()

    var body: some View {
        HStack(spacing: 12) {
            Text(model.selection.isEmpty
                 ? "Tick items to delete or back up"
                 : "\(model.selectedItems.count) selected, \(Format.bytes(model.selectedBytes))")
                .foregroundStyle(.secondary).monospacedDigit()
            if !model.selection.isEmpty { Button("Clear") { model.clearSelection() } }
            Spacer()
            backupControl
                .disabled(model.selection.isEmpty || model.working || model.scanning || !model.selectionCanBackUp)
                .help(model.selectionCanBackUp
                      ? "Copies to an external drive, checks every byte, then removes from your Mac"
                      : "Simulators, simulator runtimes, stopped containers, Colima disks and Docker build cache can only be deleted")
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

    @ViewBuilder
    private var backupControl: some View {
        if externalDrives.drives.isEmpty {
            Button {
                if let url = model.chooseBackupFolder() { Task { await model.moveSelected(to: url) } }
            } label: {
                Label("Move to Backup\u{2026}", systemImage: "externaldrive.badge.checkmark")
            }
        } else {
            Menu {
                ForEach(externalDrives.drives) { drive in
                    Button("\(drive.name) (\(Format.bytes(drive.freeBytes)) free)") {
                        Task { await model.moveSelected(to: drive.url) }
                    }
                }
                Divider()
                Button("Choose Another Folder\u{2026}") {
                    if let url = model.chooseBackupFolder() { Task { await model.moveSelected(to: url) } }
                }
            } label: {
                Label("Move to Backup", systemImage: "externaldrive.badge.checkmark")
            }
        }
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
