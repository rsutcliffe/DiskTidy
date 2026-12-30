import AppKit
import DiskTidyCore
import SwiftUI

// MARK: Worktrees & Dormant Build Folders

struct WorktreePage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Worktrees").font(.title2.weight(.semibold))
                Text("Report only. Disk Tidy never removes repositories or build folders.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 10)

            if model.worktrees.isEmpty && model.dormantArtifacts.isEmpty {
                ContentUnavailableView(
                    model.scanning ? "Scanning\u{2026}" : "No worktrees or dormant build folders found",
                    systemImage: model.scanning ? "magnifyingglass" : "arrow.triangle.branch"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !model.worktrees.isEmpty {
                        Section("Git worktrees") {
                            ForEach(model.worktrees) { report in
                                WorktreeRow(report: report)
                            }
                        }
                    }
                    if !model.dormantArtifacts.isEmpty {
                        Section("Dormant build folders (60+ days untouched)") {
                            ForEach(model.dormantArtifacts) { artifact in
                                DormantArtifactRow(artifact: artifact)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }
}

/// A worktree has no checkbox: Disk Tidy only reports it. Remove it with `git worktree remove`
/// once the state shown here says nothing would be lost.
struct WorktreeRow: View {
    let report: WorktreeReport
    @State private var copied = false

    private var color: Color {
        switch report.state {
        case .clean: return .green
        case .unsaved: return .orange
        case .unknown: return .secondary
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.triangle.branch")
                .font(.title3)
                .foregroundStyle(color)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text("\(report.project) \u{203A} \(report.name)")
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(report.state.label)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(color.opacity(0.18), in: Capsule())
                        .foregroundStyle(color)
                }
                if let branch = report.branch {
                    Text("Branch: \(branch)").font(.callout)
                }
                Text(report.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(report.path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                HStack(spacing: 10) {
                    Button(copied ? "Copied" : "Copy remove command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report.removeCommand, forType: .string)
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Open in Terminal") {
                        openInTerminal(path: report.path)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: report.path)])
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 16)
            VStack(alignment: .trailing, spacing: 4) {
                Text(Format.bytes(report.sizeBytes))
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                if let modified = report.lastModified {
                    Text("Changed " + Format.relative(modified))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 150, alignment: .trailing)
        }
        .padding(.vertical, 6)
    }

    private func openInTerminal(path: String) {
        let folderURL = URL(fileURLWithPath: path)
        if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            NSWorkspace.shared.open([folderURL], withApplicationAt: terminalURL, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(folderURL)
        }
    }
}

/// Report-only row for dormant build or dependency folders. Never selectable.
struct DormantArtifactRow: View {
    let artifact: DormantArtifact

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "folder.badge.gearshape")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(artifact.project) \u{203A} \(artifact.kind)")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(artifact.path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: artifact.path)])
                }
                .buttonStyle(.link)
                .font(.caption)
                .padding(.top, 2)
            }
            Spacer(minLength: 16)
            VStack(alignment: .trailing, spacing: 4) {
                Text(Format.bytes(artifact.sizeBytes))
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                if let modified = artifact.lastModified {
                    Text("Changed " + Format.relative(modified))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 150, alignment: .trailing)
        }
        .padding(.vertical, 6)
    }
}

// MARK: History & Offline Archive Search

struct HistoryPage: View {
    @Environment(AppModel.self) private var model
    @State private var tab = 0
    @State private var archiveQuery = ""

    private var freedLast30Days: (bytes: Int64, count: Int) {
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        let recent = model.cleanupHistory.filter { $0.date >= cutoff }
        return (recent.reduce(0) { $0 + $1.bytes }, recent.count)
    }

    private var freedLast12Months: (bytes: Int64, count: Int) {
        let cutoff = Date().addingTimeInterval(-365 * 86400)
        let recent = model.cleanupHistory.filter { $0.date >= cutoff }
        return (recent.reduce(0) { $0 + $1.bytes }, recent.count)
    }

    private var archiveMatches: [ArchiveSearchMatch] {
        ArchiveIndex.search(archiveQuery, in: model.archiveRecords)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("History").font(.title2.weight(.semibold))
                    Spacer()
                    Picker("View", selection: $tab) {
                        Text("Cleanups").tag(0)
                        Text("Offline Archive (\(model.archiveRecords.reduce(0) { $0 + $1.entries.count }))").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 280)
                }

                if tab == 0 {
                    HStack(spacing: 12) {
                        summaryCard(
                            title: "Freed in last 30 days",
                            bytes: freedLast30Days.bytes,
                            count: freedLast30Days.count
                        )
                        summaryCard(
                            title: "Freed in last 12 months",
                            bytes: freedLast12Months.bytes,
                            count: freedLast12Months.count
                        )
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search backed-up items across all drives (even when unplugged)\u{2026}", text: $archiveQuery)
                            .textFieldStyle(.plain)
                        if !archiveQuery.isEmpty {
                            Button { archiveQuery = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)

            if tab == 0 {
                if model.cleanupHistory.isEmpty {
                    ContentUnavailableView(
                        "No cleanups recorded yet",
                        systemImage: "clock",
                        description: Text("Deletions, backups and Colima trims will appear here.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(model.cleanupHistory) { entry in
                        HistoryRow(entry: entry)
                    }
                    .listStyle(.inset)
                }
            } else {
                if archiveMatches.isEmpty {
                    ContentUnavailableView(
                        model.archiveRecords.isEmpty ? "No indexed external backups yet" : "No matching archived items",
                        systemImage: "externaldrive.badge.checkmark",
                        description: Text("Items you move to an external drive (or browse in Restore) are indexed here so you can locate them even when the drive is unplugged.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(archiveMatches) { match in
                        ArchiveMatchRow(match: match)
                    }
                    .listStyle(.inset)
                }
            }
        }
    }

    private func summaryCard(title: String, bytes: Int64, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(Format.bytes(bytes))
                .font(.title2.weight(.bold))
                .monospacedDigit()
            Text("\(count) cleanup\(count == 1 ? "" : "s")")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct ArchiveMatchRow: View {
    let match: ArchiveSearchMatch

    private var driveConnected: Bool {
        FileManager.default.fileExists(atPath: match.record.backupFolder)
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: match.entry.kind == "dockerImage" ? "square.stack.3d.up"
                  : (match.entry.kind == "dockerVolume" ? "cylinder.split.1x2" : "doc"))
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(match.entry.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Label(match.record.driveName, systemImage: driveConnected ? "externaldrive.fill" : "externaldrive")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background((driveConnected ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                        .foregroundStyle(driveConnected ? Color.green : Color.secondary)
                }
                Text(match.entry.subtitle)
                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Text("Backed up \(Format.date(match.record.date))")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 12)
            if driveConnected {
                Button("Show Backup") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: match.record.backupFolder)])
                }
                .buttonStyle(.bordered).controlSize(.small)
            } else {
                Text("Drive unplugged").font(.caption2).foregroundStyle(.secondary)
            }
            if match.entry.sizeBytes > 0 {
                Text(Format.bytes(match.entry.sizeBytes))
                    .fontWeight(.semibold).monospacedDigit().frame(minWidth: 74, alignment: .trailing)
            }
        }
        .padding(.vertical, 4)
    }
}

struct HistoryRow: View {
    let entry: Cleanup

    private var badgeColor: Color {
        switch entry.action {
        case "Delete": return .red
        case "Move to backup": return .blue
        case "Trim": return .green
        default: return .secondary
        }
    }

    private var badgeLabel: String {
        switch entry.action {
        case "Delete", "Move to backup", "Trim": return entry.action
        default: return entry.action
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(entry.title)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(badgeLabel)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(badgeColor)
                }
                Text(Format.date(entry.date))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 16)
            if let folder = entry.backupFolder, FileManager.default.fileExists(atPath: folder) {
                Button("Show Backup") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Text(Format.bytes(entry.bytes))
                .fontWeight(.semibold)
                .monospacedDigit()
                .frame(minWidth: 80, alignment: .trailing)
        }
        .padding(.vertical, 4)
    }
}
