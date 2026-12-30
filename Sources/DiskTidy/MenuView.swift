import AppKit
import Charts
import DiskTidyCore
import SwiftUI

struct MenuView: View {
    @Environment(MonitorModel.self) private var monitor
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    private var isLow: Bool { monitor.free < model.preferences.lowFreeBytes }

    private var recent7d: [Snapshot] {
        guard let latest = monitor.history.last else { return monitor.history }
        let cutoff = latest.date.addingTimeInterval(-7 * 86400)
        let subset = monitor.history.filter { $0.date >= cutoff }
        return subset.count >= 2 ? subset : monitor.history
    }

    private var reclaimableColima: Int64 {
        model.colimaProfiles.reduce(0) { $0 + $1.reclaimableBytes }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(Format.bytes(monitor.free)) free")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(isLow ? Color.red : Color.primary)
                    .monospacedDigit()
                Spacer()
                if isLow {
                    Label("Low space", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                }
            }

            if recent7d.count > 1 {
                Chart(recent7d, id: \.date) {
                    LineMark(x: .value("Time", $0.date), y: .value("Free GB", Double($0.free) / 1e9))
                        .foregroundStyle(isLow ? Color.red : Color.accentColor)
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: 36)
                .accessibilityLabel("7-day free space trend")
            }

            if let swap = monitor.history.last?.sizes["Swap"] {
                Text("Swap in use: \(Format.bytes(swap)). A restart clears it.").font(.caption).foregroundStyle(.secondary)
            }

            if reclaimableColima >= 500_000_000 {
                HStack {
                    Text("Colima can trim ~\(Format.bytes(reclaimableColima))")
                        .font(.caption).foregroundStyle(.green)
                    Spacer()
                    Button("Trim Colima") { Task { await model.trimColimaNow() } }
                        .controlSize(.small)
                        .disabled(model.working)
                }
            }

            GrowthSection()
            Text(status).font(.caption).foregroundStyle(.secondary)
            Divider()
            HStack {
                Button("Open Disk Tidy") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Button("Check Now") { Task { await monitor.measure() } }.disabled(monitor.measuring)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            Toggle("Start at login", isOn: Binding(get: { monitor.startAtLogin }, set: monitor.setStartAtLogin))
            if let e = monitor.loginError { Text(e).font(.caption).foregroundStyle(.red) }
        }
        .padding(14)
        .frame(width: 360)
        .onAppear { monitor.beginVisible() }
        .onDisappear { monitor.endVisible() }
    }

    private var status: String {
        if monitor.measuring { return "Measuring folders\u{2026}" }
        guard let first = monitor.history.first, let last = monitor.history.last else { return "Not measured yet." }
        return "Folders checked \(Format.relative(last.date)). History since \(Format.date(first.date))."
    }
}

/// What grew, shared by the menu and the Overview page.
struct GrowthSection: View {
    @Environment(MonitorModel.self) private var monitor
    @State private var days = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Grew in", selection: $days) {
                Text("Last 24 hours").tag(1)
                Text("Last 7 days").tag(7)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 360)
            growthList
        }
    }

    @ViewBuilder private var growthList: some View {
        let rows = monitor.growthRows(days: days)
        if monitor.history.count < 2 {
            Text("Growth appears after the second hourly check.").font(.callout)
        } else if rows.isEmpty {
            Text("Nothing grew by 100 MB or more.").font(.callout)
        } else {
            ForEach(rows.prefix(8)) { row in
                let g = row.growth
                let target = row.target
                Button {
                    if let target { AppDelegate.open(itemID: target) } else { AppDelegate.inspectFolder(path: g.path) }
                } label: {
                    HStack {
                        Image(systemName: target == nil ? "folder.badge.magnifyingglass" : "arrow.up.forward.app")
                            .foregroundStyle(.secondary).frame(width: 16)
                        Text(name(g.path)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("+" + Format.bytes(g.delta)).monospacedDigit()
                    }
                }
                .buttonStyle(.plain)
                .help("\(g.path)\nNow \(Format.bytes(g.size))\n\(target == nil ? "Inspect folder breakdown in Disk Tidy" : "Opens in Disk Tidy")")
                .contextMenu {
                    if g.path != "Swap" {
                        Button("Inspect Folder Breakdown") { AppDelegate.inspectFolder(path: g.path) }
                        Button("Show in Finder") { reveal(g.path) }
                    }
                }
                .disabled(g.path == "Swap")
            }
        }
    }

    private func name(_ path: String) -> String {
        if let simulator = monitor.names[path] { return "Simulator: " + simulator }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    private func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
