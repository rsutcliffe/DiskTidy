import AppKit
import Charts
import DiskTidyCore
import SwiftUI

// MARK: Overview

struct OverviewPage: View {
    @Environment(AppModel.self) private var model
    @Environment(MonitorModel.self) private var monitor
    @Binding var confirmDelete: Bool
    @Binding var inspectedID: String?
    @State private var chartRangeDays = 7
    @State private var selectedDate: Date?
    @State private var confirmThinSnapshots = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                hero
                actionStrip
                if let space = model.diskSpace, !space.localSnapshots.isEmpty {
                    snapshotsBanner(space)
                }
                if reclaimableColimaBytes >= 500_000_000 {
                    colimaTrimBanner
                }
                if model.dockerStatus == .notRunning {
                    DockerStatusLine(status: model.dockerStatus, runtime: model.containerRuntime)
                }
                GrowthSection()
                let check = model.visibleItems.filter { $0.safety == .checkFirst && $0.sizeBytes > 1_000_000_000 && model.blocked[$0.id] == nil }
                if !check.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Worth checking").font(.headline)
                        ForEach(check) { item in
                            ItemRow(item: item, isOn: model.binding(for: item.id), inspectedID: $inspectedID)
                            Divider()
                        }
                    }
                }
            }
            .padding(20)
        }
        .alert("Thin local APFS snapshots?", isPresented: $confirmThinSnapshots) {
            Button("Thin Snapshots") { Task { await model.thinLocalSnapshots() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Asks macOS (tmutil thinlocalsnapshots) to release older local Time Machine snapshots so recently deleted space becomes free. Your files and external backups are untouched.")
        }
    }

    private var free: Int64 { monitor.free }

    private var reclaimableColimaBytes: Int64 {
        model.colimaProfiles.reduce(0) { $0 + $1.reclaimableBytes }
    }

    private var filteredHistory: [Snapshot] {
        guard let latest = monitor.history.last else { return monitor.history }
        let cutoff = latest.date.addingTimeInterval(-Double(chartRangeDays) * 86400)
        let subset = monitor.history.filter { $0.date >= cutoff }
        return subset.count >= 2 ? subset : monitor.history
    }

    private var hoveredSnapshot: Snapshot? {
        guard let target = selectedDate else { return nil }
        return filteredHistory.min { abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target)) }
    }

    private var hero: some View {
        HStack(alignment: .bottom, spacing: 30) {
            VStack(alignment: .leading, spacing: 4) {
                Text(Format.bytes(free)).font(.system(size: 40, weight: .bold)).monospacedDigit()
                let total = model.totalBytes
                Text("free of \(Format.bytes(total))").foregroundStyle(.secondary)
                if let purgeable = model.diskSpace?.purgeableBytes, purgeable >= 100_000_000 {
                    Text("Plus \(Format.bytes(purgeable)) macOS purgeable space")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ProgressView(value: Double(max(total - free, 0)), total: Double(max(total, 1)))
                    .tint(free < model.preferences.lowFreeBytes ? .red : .accentColor)
                    .frame(width: 240)
                    .accessibilityLabel("Disk space used")
            }
            VStack(alignment: .trailing, spacing: 6) {
                if monitor.history.count > 1 {
                    HStack {
                        if let snap = hoveredSnapshot {
                            Text("\(Format.date(snap.date)): \(Format.bytes(snap.free)) free")
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("Range", selection: $chartRangeDays) {
                            Text("24 h").tag(1)
                            Text("7 d").tag(7)
                            Text("30 d").tag(30)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 140)
                    }
                    Chart(filteredHistory, id: \.date) {
                        LineMark(x: .value("Time", $0.date), y: .value("Free GB", Double($0.free) / 1e9))
                        if let snap = hoveredSnapshot, snap.date == $0.date {
                            PointMark(x: .value("Time", snap.date), y: .value("Free GB", Double(snap.free) / 1e9))
                        }
                    }
                    .chartXAxis(.hidden)
                    .chartXSelection(value: $selectedDate)
                    .frame(height: 76)
                    .accessibilityLabel("Free space over time")
                } else {
                    Text("The free space trend appears after the second hourly check.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .padding(18)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var actionStrip: some View {
        HStack(spacing: 12) {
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
            if !model.visibleItems.isEmpty {
                Button("Browse all largest first") { model.page = .allItems }
                    .buttonStyle(.bordered).controlSize(.large)
            }
        }
    }

    private func snapshotsBanner(_ space: DiskSpaceInfo) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                .font(.title3).foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(space.localSnapshots.count) local APFS snapshot\(space.localSnapshots.count == 1 ? "" : "s") on this Mac")
                    .fontWeight(.medium)
                Text("Snapshots can keep deleted files on disk until macOS thins them. Latest: \(space.localSnapshots.last?.dateLabel ?? "unknown").")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Thin Snapshots\u{2026}") { confirmThinSnapshots = true }
                .disabled(model.working)
        }
        .padding(12)
        .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private var colimaTrimBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "externaldrive.badge.minus").font(.title3).foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("Colima can return about \(Format.bytes(reclaimableColimaBytes)) to macOS")
                    .fontWeight(.medium)
                Text("Trimming hands unused blocks inside the running Colima VM back to your SSD without deleting any containers, images or volumes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Trim Colima") { Task { await model.trimColimaNow() } }
                .buttonStyle(.borderedProminent).tint(.green)
                .disabled(model.working)
        }
        .padding(12)
        .background(.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: All Items (Largest First)

struct AllItemsPage: View {
    @Environment(AppModel.self) private var model
    @Binding var searchText: String
    @Binding var safetyFilter: Safety?
    @Binding var inspectedID: String?
    var searchFocused: FocusState<Bool>.Binding

    private var filtered: [CleanupItem] {
        model.visibleItems.filter { item in
            if let s = safetyFilter, item.safety != s { return false }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if q.isEmpty { return true }
            return item.title.localizedCaseInsensitiveContains(q)
                || item.category.title.localizedCaseInsensitiveContains(q)
                || item.contents.localizedCaseInsensitiveContains(q)
                || item.location.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("All items (largest first)").font(.title2.weight(.semibold))
                    Spacer()
                    Text("\(filtered.count) item\(filtered.count == 1 ? "" : "s"), \(Format.bytes(filtered.reduce(0) { $0 + $1.sizeBytes }))")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                SearchFilterBar(searchText: $searchText, safetyFilter: $safetyFilter, searchFocused: searchFocused)
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 10)

            if filtered.isEmpty {
                ContentUnavailableView(
                    model.scanning ? "Scanning\u{2026}" : (searchText.isEmpty && safetyFilter == nil ? "Nothing to tidy" : "No matching items"),
                    systemImage: model.scanning ? "magnifyingglass" : "sparkles")
                    .frame(maxHeight: .infinity)
            } else {
                List(filtered) { item in
                    ItemRow(item: item, isOn: model.binding(for: item.id), inspectedID: $inspectedID, showCategory: true)
                }
                .listStyle(.inset)
            }
        }
    }
}

// MARK: Area Page

struct AreaPage: View {
    @Environment(AppModel.self) private var model
    let area: Area
    @Binding var searchText: String
    @Binding var safetyFilter: Safety?
    @Binding var inspectedID: String?
    var searchFocused: FocusState<Bool>.Binding

    private func filteredGroups() -> [CategoryGroup] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.groups(in: area).compactMap { g in
            let matching = g.items.filter { item in
                if let s = safetyFilter, item.safety != s { return false }
                if q.isEmpty { return true }
                return item.title.localizedCaseInsensitiveContains(q)
                    || item.contents.localizedCaseInsensitiveContains(q)
                    || item.location.localizedCaseInsensitiveContains(q)
            }
            return matching.isEmpty ? nil : CategoryGroup(category: g.category, items: matching)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(area.rawValue).font(.title2.weight(.semibold))
                if area == .docker { DockerStatusLine(status: model.dockerStatus, runtime: model.containerRuntime) }
                if area == .colima && !model.colimaProfiles.isEmpty {
                    ColimaProfilesCard()
                }
                if area == .claude && model.protectedCount > 0 {
                    Text("Kept by your rules: \(model.protectedCount) sessions, \(Format.bytes(model.protectedBytes))")
                        .font(.caption).foregroundStyle(.secondary)
                        .help(model.protected.map { "\($0.reason): \($0.count) (\(Format.bytes($0.bytes)))" }.joined(separator: "\n"))
                }
                if !model.items(in: area).isEmpty {
                    SearchFilterBar(searchText: $searchText, safetyFilter: $safetyFilter, searchFocused: searchFocused)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 8)

            let groups = filteredGroups()
            if groups.isEmpty {
                ContentUnavailableView(
                    model.scanning ? "Scanning\u{2026}" : (model.items(in: area).isEmpty ? "Nothing to tidy" : "No matching items"),
                    systemImage: model.scanning ? "magnifyingglass" : "sparkles")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(groups) { group in
                            Section {
                                ForEach(group.items) {
                                    ItemRow(item: $0, isOn: model.binding(for: $0.id), inspectedID: $inspectedID).id($0.id)
                                }
                            } header: {
                                GroupHeader(group: group)
                            }
                        }
                    }
                    .listStyle(.inset)
                    .task(id: model.focusID) {
                        guard let id = model.focusID else { return }
                        inspectedID = id
                        try? await Task.sleep(for: .milliseconds(200))
                        proxy.scrollTo(id, anchor: .center)
                        model.focusID = nil
                    }
                }
            }
        }
    }
}

struct ColimaProfilesCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Active Colima VMs (measured, never deleted)").font(.subheadline.weight(.semibold))
                Spacer()
                if model.colimaProfiles.contains(where: \.running) {
                    Button("Trim Colima") { Task { await model.trimColimaNow() } }
                        .controlSize(.small)
                        .disabled(model.working)
                }
            }
            ForEach(model.colimaProfiles) { profile in
                HStack(spacing: 10) {
                    Circle().fill(profile.running ? Color.green : Color.secondary).frame(width: 8, height: 8)
                    Text(profile.name).fontWeight(.medium)
                    Text(profile.running ? "Running" : "Stopped").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if let used = profile.guestUsedBytes {
                        Text("\(Format.bytes(used)) used inside VM")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    if profile.reclaimableBytes >= 100_000_000 {
                        Text("~\(Format.bytes(profile.reclaimableBytes)) trimmable")
                            .font(.caption.weight(.semibold)).foregroundStyle(.green).monospacedDigit()
                    }
                    Text(Format.bytes(profile.hostDiskBytes)).font(.callout.weight(.semibold)).monospacedDigit()
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: Shared Controls

struct SearchFilterBar: View {
    @Binding var searchText: String
    @Binding var safetyFilter: Safety?
    var searchFocused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter by name, path or description\u{2026}", text: $searchText)
                    .textFieldStyle(.plain)
                    .focused(searchFocused)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))

            filterPill("All", nil)
            filterPill("Safe", .safe)
            filterPill("Check first", .checkFirst)
            filterPill("Back up", .backupFirst)
            filterPill("Move only", .moveOnly)
        }
    }

    private func filterPill(_ label: String, _ safety: Safety?) -> some View {
        let active = safetyFilter == safety
        return Button(label) { safetyFilter = active ? nil : safety }
            .buttonStyle(.plain)
            .font(.caption.weight(active ? .semibold : .regular))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(active ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1), in: Capsule())
            .foregroundStyle(active ? Color.accentColor : Color.primary)
    }
}

struct DockerStatusLine: View {
    let status: DockerScanner.Status
    let runtime: ContainerRuntime
    var body: some View {
        switch status {
        case .ready:
            Label("Docker included", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
        case .notRunning:
            Label(runtime.startHint, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
        case .notInstalled:
            Label("Docker not found", systemImage: "minus.circle").font(.caption).foregroundStyle(.secondary)
        }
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
    @Binding var inspectedID: String?
    var showCategory = false

    var body: some View {
        let reason = model.blocked[item.id]
        let color = reason == nil ? SafetyStyle.color(item.safety) : .secondary
        let isInspected = inspectedID == item.id
        HStack(spacing: 10) {
            Toggle("Select \(item.title)", isOn: $isOn).toggleStyle(.checkbox).labelsHidden()
                .disabled(reason != nil)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(item.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Label(reason == nil ? item.safety.label : "In use",
                          systemImage: reason == nil ? SafetyStyle.symbol(item.safety) : "pause.circle")
                        .font(.caption2.weight(.semibold)).foregroundStyle(color)
                    if showCategory {
                        Text(item.category.title)
                            .font(.caption2).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(.quaternary.opacity(0.6), in: Capsule())
                    }
                }
                Text(reason?.replacingOccurrences(of: "\(item.title): ", with: "") ?? (item.category == .codeTranscripts ? item.contents : item.whySafe))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if let again = model.regrowth[item.id] {
                    Label(again, systemImage: "arrow.counterclockwise").font(.caption).foregroundStyle(.orange)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { inspectedID = item.id }

            Spacer(minLength: 16)
            VStack(alignment: .trailing, spacing: 2) {
                Text(Format.bytes(item.sizeBytes)).fontWeight(.semibold).monospacedDigit()
                Text(dateLine).font(.caption2).foregroundStyle(.secondary)
            }
            Button {
                inspectedID = isInspected ? nil : item.id
            } label: {
                Image(systemName: isInspected ? "info.circle.fill" : "info.circle")
                    .foregroundStyle(isInspected ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Inspect details")
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
        .background(isInspected ? Color.accentColor.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .contextMenu {
            Button("Inspect Details") { inspectedID = item.id }
            if !item.paths.isEmpty {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(item.paths.map(URL.init(fileURLWithPath:)))
                }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.paths[0], forType: .string)
                }
            }
            Divider()
            Button("Always Keep (Hide from Lists)") { model.toggleIgnore(item.id) }
        }
    }

    private var dateLine: String {
        if let a = item.lastAccessed { return "Used " + Format.relative(a) }
        if let m = item.lastModified { return "Changed " + Format.relative(m) }
        return ""
    }
}
