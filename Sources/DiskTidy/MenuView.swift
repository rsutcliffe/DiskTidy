import AppKit
import DiskTidyCore
import SwiftUI

struct MenuView: View {
    @Environment(MonitorModel.self) private var monitor
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(Format.bytes(monitor.free)) free").font(.title2.weight(.semibold)).monospacedDigit()
            if let swap = monitor.history.last?.sizes["Swap"] {
                Text("Swap in use: \(Format.bytes(swap)). A restart clears it.").font(.caption).foregroundStyle(.secondary)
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
    }

    private var status: String {
        if monitor.measuring { return "Measuring folders…" }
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
        let grown = Monitor.growth(monitor.history, window: Double(days) * 86400)
        if monitor.history.count < 2 {
            Text("Growth appears after the second hourly check.").font(.callout)
        } else if grown.isEmpty {
            Text("Nothing grew by 100 MB or more.").font(.callout)
        } else {
            ForEach(grown.prefix(8)) { g in
                let target = target(g)
                Button {
                    if let target { AppDelegate.open(itemID: target) } else { reveal(g.path) }
                } label: {
                    HStack {
                        Image(systemName: target == nil ? "folder" : "arrow.up.forward.app")
                            .foregroundStyle(.secondary).frame(width: 16)
                        Text(name(g.path)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("+" + Format.bytes(g.delta)).monospacedDigit()
                    }
                }
                .buttonStyle(.plain)
                .help("\(g.path)\nNow \(Format.bytes(g.size))\n\(target == nil ? "Shows in Finder" : "Opens in Disk Tidy")")
                .disabled(g.path == "Swap")
            }
        }
    }

    private func name(_ path: String) -> String {
        if let simulator = monitor.names[path] { return "Simulator: " + simulator }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    /// What clicking opens in Disk Tidy: the item behind the growth, or the Docker page for Colima.
    /// Nil means the folder opens in Finder.
    private func target(_ g: Growth) -> String? {
        let history = monitor.history
        if let after = history.last, let before = Monitor.base(history, window: Double(days) * 86400),
           let id = Monitor.itemID(behind: g.path, delta: g.delta, from: before, to: after) {
            return id
        }
        return g.path.contains("/.colima/") ? AppModel.areaPrefix + Area.docker.rawValue : nil
    }

    private func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
