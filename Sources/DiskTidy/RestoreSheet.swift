import AppKit
import DiskTidyCore
import SwiftUI

// MARK: Progress Sheet

struct ProgressSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                ProgressView().controlSize(.small)
                Text("Working\u{2026}").font(.headline)
                Spacer()
                Button("Cancel") { model.cancel() }
            }
            if let progress = model.progress {
                ProgressView(value: progress)
                    .accessibilityLabel("Copying and checking")
            }
            if let bytes = model.progressBytes {
                Text(transferStatsLine(bytes: bytes, startedAt: model.transferStartedAt))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Text("Large items take a while: each file is copied and then compared byte for byte.")
                .font(.caption)
                .foregroundStyle(.secondary)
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

    private func transferStatsLine(bytes: (done: Int64, total: Int64), startedAt: Date?) -> String {
        var parts = ["\(Format.bytes(bytes.done)) of \(Format.bytes(bytes.total))"]
        if let startedAt {
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed >= 0.5 && bytes.done > 0 {
                let bytesPerSec = Double(bytes.done) / elapsed
                let mbPerSec = bytesPerSec / 1_000_000
                parts.append(String(format: "%.1f MB/s", mbPerSec))
                let remaining = max(0, bytes.total - bytes.done)
                if bytesPerSec > 0 && remaining > 0 {
                    let etaSeconds = Int(Double(remaining) / bytesPerSec)
                    parts.append("about \(formatDuration(etaSeconds)) left")
                }
            }
        }
        return parts.joined(separator: ", ")
    }

    private func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(max(1, seconds))s" }
        let mins = seconds / 60
        let secs = seconds % 60
        if mins < 60 { return secs > 0 ? "\(mins)m \(secs)s" : "\(mins)m" }
        let hours = mins / 60
        let remMins = mins % 60
        return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
    }
}

// MARK: Restore Sheet

struct RestoreSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var drives = ExternalDrives()
    @State private var folder: URL?
    @State private var sets: [BackupSet] = []
    @State private var loadingBackups = false
    @State private var backupRootBytes: Int64 = 0
    @State private var searched = false
    @State private var pending: BackupSet?
    @State private var chosen: Set<String> = []
    @State private var report: RestoreReport?
    @State private var verifyResults: [String: VerifyReport] = [:]
    @State private var verifyingSetID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Restore a backup").font(.title2.weight(.semibold))
            Text("Copies what you choose from a backup back to its original location and checks every byte. Anything already at an original location is left alone, and the backup is never deleted.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            drivePicker

            if let folder {
                HStack(spacing: 8) {
                    Text(folder.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if backupRootBytes > 0 {
                        Text("Backups using \(Format.bytes(backupRootBytes))")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    let backupRoot = folder.lastPathComponent == "DiskTidyBackup"
                        ? folder.path : folder.path + "/DiskTidyBackup"
                    if FileManager.default.fileExists(atPath: backupRoot) {
                        Button("Open Folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: backupRoot)])
                        }
                        .buttonStyle(.link).font(.caption)
                    }
                }
            }

            if loadingBackups {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading backups from drive\u{2026}").font(.callout).foregroundStyle(.secondary)
                }
            } else if searched && sets.isEmpty {
                Label("No Disk Tidy backups found there.", systemImage: "questionmark.folder")
                    .foregroundStyle(.secondary)
            }

            if !sets.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(sets) { set in
                            backupSetCard(set)
                        }
                    }
                }
                .frame(maxHeight: 340)
            }

            if model.working {
                VStack(alignment: .leading, spacing: 6) {
                    if let progress = model.progress {
                        ProgressView(value: progress)
                            .accessibilityLabel("Restoring and verifying")
                    }
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(model.log.last ?? "Working\u{2026}")
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        Button("Cancel") { model.cancel() }
                    }
                }
            }

            if let report { RestoreOutcome(report: report) }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.working)
            }
        }
        .padding(20)
        .frame(width: 600)
        .toast(inRestoreSheet: true)
    }

    private var drivePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !drives.drives.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(drives.drives, id: \.url) { drive in
                            let selected = folder?.path == drive.url.path
                            Button {
                                selectFolder(drive.url)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "externaldrive.fill")
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(drive.name).font(.caption.weight(.semibold))
                                        Text("\(Format.bytes(drive.freeBytes)) free")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .monospacedDigit()
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 8)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(model.working)
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Button("Choose Folder\u{2026}") {
                    if let url = model.chooseRestoreFolder() {
                        selectFolder(url)
                    }
                }
                .disabled(model.working)
                if drives.drives.isEmpty {
                    Text("No external drives detected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func selectFolder(_ url: URL) {
        folder = url
        loadingBackups = true
        searched = false
        sets = []
        backupRootBytes = 0
        pending = nil
        report = nil
        verifyResults = [:]
        let path = url.path
        let driveName = url.lastPathComponent
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> ([BackupSet], Int64) in
                let found = Restorer.findBackups(in: path)
                    .sorted { ($0.date ?? .distantPast, $0.folder) > ($1.date ?? .distantPast, $1.folder) }
                let backupRoot = (path as NSString).lastPathComponent == "DiskTidyBackup"
                    ? path : path + "/DiskTidyBackup"
                let total = FileStats.exists(backupRoot) ? FileStats.usage(of: backupRoot).allocatedBytes : 0
                for set in found {
                    _ = ArchiveIndex.record(from: set, driveName: driveName, drivePath: path)
                }
                return (found, total)
            }.value
            guard folder?.path == path else { return }
            sets = result.0
            backupRootBytes = result.1
            loadingBackups = false
            searched = true
            await model.refreshArchiveIndex()
        }
    }

    private func backupSetCard(_ set: BackupSet) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(set.date.map(Format.date) ?? (set.folder as NSString).lastPathComponent)
                            .font(.headline)
                        if set.totalBytes > 0 {
                            Text(Format.bytes(set.totalBytes))
                                .font(.callout.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(summary(set))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(verifyingSetID == set.id ? "Verifying\u{2026}" : "Verify") {
                    verifyingSetID = set.id
                    Task {
                        let result = await model.verifyBackup(set)
                        if let result { verifyResults[set.id] = result }
                        if verifyingSetID == set.id { verifyingSetID = nil }
                    }
                }
                .disabled(model.working)

                Button("Restore\u{2026}") {
                    if pending == set {
                        pending = nil
                    } else {
                        pending = set
                        chosen = Set(set.richEntries.map(\.id))
                    }
                }
                .disabled(model.working)
            }

            if let verify = verifyResults[set.id] {
                verifyOutcomeView(verify)
            }

            if pending == set {
                picker(set)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func verifyOutcomeView(_ verify: VerifyReport) -> some View {
        if verify.ok {
            let message: String = {
                if verify.verified > 0 && verify.unhashed > 0 {
                    return "Verified \(verify.verified) item(s) (\(verify.unhashed) without checksums)."
                } else if verify.verified > 0 {
                    return "Verified \(verify.verified) item(s) successfully."
                } else {
                    return "No checksums recorded in this backup (\(verify.unhashed) item(s))."
                }
            }()
            Label(message, systemImage: "checkmark.shield")
                .font(.caption)
                .foregroundStyle(verify.verified > 0 ? .green : .secondary)
        } else {
            VStack(alignment: .leading, spacing: 3) {
                Label("Verification found \(verify.failures.count) issue(s):", systemImage: "exclamationmark.triangle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                ForEach(Array(verify.failures.prefix(5)), id: \.self) { failure in
                    Text(failure).font(.caption2).foregroundStyle(.red)
                }
                if verify.failures.count > 5 {
                    Text("and \(verify.failures.count - 5) more.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Selective restore picker using rich entries.
    private func picker(_ set: BackupSet) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 10) {
                Button("Select all") {
                    chosen = Set(set.richEntries.map(\.id))
                }
                .buttonStyle(.link)
                .font(.caption)
                Button("Clear") {
                    chosen.removeAll()
                }
                .buttonStyle(.link)
                .font(.caption)
                Spacer()
                Text("\(chosen.count) of \(set.richEntries.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(set.richEntries) { entry in
                        Toggle(isOn: Binding(
                            get: { chosen.contains(entry.id) },
                            set: { on in if on { chosen.insert(entry.id) } else { chosen.remove(entry.id) } }
                        )) {
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.title)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(entry.subtitle)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 12)
                                Text(Format.bytes(entry.sizeBytes))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(CGFloat(set.richEntries.count) * 34 + 6, 180))
            Text("Files go back to their original paths. Nothing that already exists there is overwritten.")
                .font(.caption)
                .foregroundStyle(.secondary)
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
                .font(.headline)
                .foregroundStyle(report.failures.isEmpty ? .green : .orange)
            ForEach(report.skipped, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
            ForEach(report.failures, id: \.self) { Text($0).font(.caption).foregroundStyle(.red) }
            Text("The backup is still on the drive. Rescan, and delete it yourself once you are happy.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
