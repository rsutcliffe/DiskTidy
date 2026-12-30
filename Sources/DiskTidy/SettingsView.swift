import AppKit
import DiskTidyCore
import SwiftUI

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

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView {
            TranscriptsSettingsTab()
                .tabItem { Label("Transcripts", systemImage: "text.bubble") }

            AlertsSettingsTab()
                .tabItem { Label("Alerts", systemImage: "bell") }

            CodeFoldersSettingsTab()
                .tabItem { Label("Code folders", systemImage: "folder") }

            AlwaysKeepSettingsTab()
                .tabItem { Label("Always keep", systemImage: "pin.slash") }

            DiagnosticsSettingsTab()
                .tabItem { Label("Diagnostics", systemImage: "stethoscope") }
        }
        .frame(width: 560)
        .frame(minHeight: 380)
    }
}

private struct TranscriptsSettingsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 14) {
            Text("Claude Code transcript protection")
                .font(.headline)
            Text("These rules protect recent Claude Code conversation transcripts so only older sessions are offered for removal or backup.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 10) {
                Stepper(
                    "Always keep the newest \(model.rules.keepNewest) session\(model.rules.keepNewest == 1 ? "" : "s") per project",
                    value: $model.rules.keepNewest,
                    in: 0...50
                )
                Stepper(
                    "Never offer transcripts changed in the last \(model.rules.minAgeDays) day\(model.rules.minAgeDays == 1 ? "" : "s")",
                    value: $model.rules.minAgeDays,
                    in: 0...365
                )
                Stepper(
                    "If the project folder still exists, wait \(model.rules.liveProjectDays) day\(model.rules.liveProjectDays == 1 ? "" : "s")",
                    value: $model.rules.liveProjectDays,
                    in: 0...730
                )
            }

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("Apply and Rescan") {
                    Task { await model.scan() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.scanning || model.working)
            }
        }
        .padding(20)
    }
}

private struct AlertsSettingsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 16) {
            Text("Disk space notifications")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Stepper(
                    "Low free space warning below \(model.preferences.lowFreeGB) GB",
                    value: $model.preferences.lowFreeGB,
                    in: 5...200
                )
                Text("Sends an alert when free space on your startup volume drops below this amount.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Stepper(
                    "Sudden drop warning at \(model.preferences.sharpDropGB) GB",
                    value: $model.preferences.sharpDropGB,
                    in: 1...50
                )
                Text("Alerts straight away when free space falls by this much between five-minute checks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Stepper(
                    "Daily drop warning at \(model.preferences.slowDropGB) GB",
                    value: $model.preferences.slowDropGB,
                    in: 5...100
                )
                Text("Alerts once a day if free space has fallen by this much over the past 24 hours, catching steady leaks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Remind me when a known backup drive is plugged in", isOn: $model.preferences.backupDriveReminder)
                Text("Sends a gentle reminder at most once a day when an external drive holding DiskTidyBackup is connected and 5 GB or more can be offloaded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(20)
    }
}

private struct CodeFoldersSettingsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Folders checked for Git worktrees and dormant build artefacts")
                .font(.headline)
            Text("Disk Tidy checks these root folders for leftover worktrees and old build directories inside inactive repositories.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            List {
                ForEach(model.preferences.codeRoots, id: \.self) { root in
                    HStack {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                        Text((root as NSString).abbreviatingWithTildeInPath)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(root)
                        Spacer()
                        Button {
                            removeFolder(root)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .disabled(model.preferences.codeRoots.count <= 1)
                        .help(model.preferences.codeRoots.count <= 1
                              ? "Keep at least one code folder"
                              : "Remove folder from list")
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(minHeight: 140)

            HStack {
                Button("Add folder\u{2026}") {
                    addFolder()
                }
                Button("Reset to ~/Code") {
                    model.preferences.codeRoots = [NSHomeDirectory() + "/Code"]
                }
                .disabled(model.preferences.codeRoots == [NSHomeDirectory() + "/Code"])
                Spacer()
                Button("Rescan now") {
                    Task { await model.scan() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.scanning || model.working)
            }
        }
        .padding(20)
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        panel.prompt = "Add Folder"
        panel.message = "Choose a folder containing your code repositories."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        if !model.preferences.codeRoots.contains(path) {
            model.preferences.codeRoots.append(path)
        }
    }

    private func removeFolder(_ path: String) {
        guard model.preferences.codeRoots.count > 1 else { return }
        model.preferences.codeRoots.removeAll { $0 == path }
    }
}

private struct AlwaysKeepSettingsTab: View {
    @Environment(AppModel.self) private var model

    private var unmappedIgnoredIDs: [String] {
        let present = Set(model.ignoredItems.map(\.id))
        return model.preferences.ignoredIDs.filter { !present.contains($0) }.sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Always keep")
                .font(.headline)
            Text("Items marked as Always keep are hidden from cleanup lists and excluded from safe-cleanup selections.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if model.ignoredItems.isEmpty && unmappedIgnoredIDs.isEmpty {
                ContentUnavailableView(
                    "No items kept",
                    systemImage: "pin.slash",
                    description: Text("You can hide any item from the inspector using Always keep.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(model.ignoredItems) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.category.symbol)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("\(item.category.title) (\(Format.bytes(item.sizeBytes)))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Show again") {
                                model.toggleIgnore(item.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    ForEach(unmappedIgnoredIDs, id: \.self) { id in
                        HStack(spacing: 10) {
                            Image(systemName: "questionmark.folder")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text((id as NSString).abbreviatingWithTildeInPath)
                                    .font(.callout.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(id)
                                Text("Not in the current scan")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Show again") {
                                model.toggleIgnore(id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
            }
        }
        .padding(20)
    }
}

private struct DiagnosticsSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var checks: [DiagnosticCheck] = []
    @State private var running = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Live self-check").font(.headline)
                    Text("Checks tool paths and live running-app detection on this Mac without modifying anything.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(copied ? "Copied" : "Copy report") {
                    let report = checks.map { "[\($0.status.rawValue.uppercased())] \($0.name): \($0.detail)" }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report, forType: .string)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(2)); copied = false }
                }
                .disabled(checks.isEmpty)
                Button("Run checks") { Task { await runChecks() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(running)
            }

            if running && checks.isEmpty {
                ProgressView("Running checks\u{2026}")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(checks) { check in
                    HStack(spacing: 10) {
                        Image(systemName: icon(check.status))
                            .foregroundStyle(color(check.status))
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.name).fontWeight(.medium)
                            Text(check.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
            }
        }
        .padding(20)
        .task { await runChecks() }
    }

    private func runChecks() async {
        running = true
        let desktopApp = NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == "com.anthropic.claudefordesktop" || $0.localizedName == "Claude"
        }
        let desktopCheck = DiagnosticCheck(
            name: "Claude Desktop (NSWorkspace)",
            status: .info,
            detail: desktopApp.map { "Running (bundle ID: \($0.bundleIdentifier ?? "unknown"), name: \($0.localizedName ?? "unknown"))" } ?? "Not running"
        )
        let coreChecks = await Task.detached(priority: .userInitiated) {
            SystemStorage.runDiagnostics()
        }.value
        checks = [desktopCheck] + coreChecks
        running = false
    }

    private func icon(_ status: DiagnosticCheck.Status) -> String {
        switch status {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private func color(_ status: DiagnosticCheck.Status) -> Color {
        switch status {
        case .ok: return .green
        case .warning: return .orange
        case .info: return .secondary
        }
    }
}
