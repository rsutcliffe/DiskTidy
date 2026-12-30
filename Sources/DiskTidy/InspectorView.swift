import AppKit
import DiskTidyCore
import SwiftUI

/// Collapsible right-hand inspector showing full details, paths, regrowth history
/// and exact actions for the focused item.
struct InspectorView: View {
    @Environment(AppModel.self) private var model
    let item: CleanupItem
    @State private var copiedPath: String?

    var body: some View {
        let reason = model.blocked[item.id]
        let isIgnored = model.preferences.ignoredIDs.contains(item.id)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: item.category.symbol)
                        .font(.title2)
                        .foregroundStyle(reason == nil ? SafetyStyle.color(item.safety) : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.headline).textSelection(.enabled)
                        Text(item.category.title).font(.caption).foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    Label(reason == nil ? item.safety.label : "In use",
                          systemImage: reason == nil ? SafetyStyle.symbol(item.safety) : "pause.circle")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background((reason == nil ? SafetyStyle.color(item.safety) : Color.secondary).opacity(0.16), in: Capsule())
                        .foregroundStyle(reason == nil ? SafetyStyle.color(item.safety) : .secondary)
                    Spacer()
                    Text(Format.bytes(item.sizeBytes)).font(.title3.weight(.semibold)).monospacedDigit()
                }

                if let full = item.backupSizeBytes, full > item.sizeBytes {
                    Text("Backup archive size: about \(Format.bytes(full)) (includes shared Docker layers).")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if let reason {
                    Label(reason, systemImage: "pause.circle.fill")
                        .font(.callout)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                if let again = model.regrowth[item.id] {
                    Label(again, systemImage: "arrow.counterclockwise")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }

                Divider()

                section("What this is") {
                    Text(item.contents).font(.callout).fixedSize(horizontal: false, vertical: true)
                }

                section("Safety and impact") {
                    Text(item.whySafe).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Text("Delete cost: \(DeleteCost(item).title). \(DeleteCost(item).cost)")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section("Dates") {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                        GridRow {
                            Text("Last accessed").font(.caption).foregroundStyle(.secondary)
                            Text(Format.date(item.lastAccessed)).font(.caption).monospacedDigit()
                        }
                        GridRow {
                            Text("Last changed").font(.caption).foregroundStyle(.secondary)
                            Text(Format.date(item.lastModified)).font(.caption).monospacedDigit()
                        }
                    }
                }

                section("Exact action if removed") {
                    Text(actionSummary)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                }

                section("Location") {
                    if item.paths.isEmpty {
                        Text(item.location).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(item.paths.prefix(6), id: \.self) { path in
                                HStack(spacing: 6) {
                                    Text((path as NSString).abbreviatingWithTildeInPath)
                                        .font(.caption2.monospaced())
                                        .lineLimit(2)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                    Spacer(minLength: 4)
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(path, forType: .string)
                                        copiedPath = path
                                        Task {
                                            try? await Task.sleep(for: .seconds(2))
                                            if copiedPath == path { copiedPath = nil }
                                        }
                                    } label: {
                                        Image(systemName: copiedPath == path ? "checkmark" : "doc.on.doc")
                                    }
                                    .buttonStyle(.plain)
                                    .help("Copy full path")
                                }
                            }
                            if item.paths.count > 6 {
                                Text("and \(item.paths.count - 6) more files").font(.caption2).foregroundStyle(.secondary)
                            }
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting(item.paths.map(URL.init(fileURLWithPath:)))
                            } label: {
                                Label("Show in Finder", systemImage: "folder")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                Divider()

                Button {
                    model.toggleIgnore(item.id)
                } label: {
                    Label(isIgnored ? "Show in lists again" : "Always keep (hide from lists)",
                          systemImage: isIgnored ? "eye" : "pin.slash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(16)
        }
        .frame(minWidth: 270, idealWidth: 300, maxWidth: 340)
        .background(.background.secondary)
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private var actionSummary: String {
        switch item.kind {
        case .files:
            if item.safety == .moveOnly {
                return "Move only: copies to external drive, flushes, checks every byte, then removes original."
            }
            if item.paths.count == 1 {
                return "Remove \((item.paths[0] as NSString).abbreviatingWithTildeInPath)"
            }
            return "Remove \(item.paths.count) files under \((item.location as NSString).abbreviatingWithTildeInPath)"
        case .dockerImage(let id, let refs):
            let targets = refs.isEmpty ? [String(id.prefix(19))] : refs
            return "docker image rm " + targets.joined(separator: " ")
        case .dockerVolume(let name):
            return item.safety == .moveOnly
                ? "Move only: export volume \(name) to .tgz, verify archive, then docker volume rm \(name)"
                : "docker volume rm \(name)"
        case .dockerBuildCache:
            return "docker builder prune --all --force"
        case .dockerContainer(let id, _):
            return "docker container rm \(String(id.prefix(12)))"
        case .simulator(let udid):
            return "xcrun simctl erase \(udid)"
        case .simulatorRuntime(let id):
            return "xcrun simctl runtime delete \(id)"
        case .unavailableSimulators:
            return "xcrun simctl delete unavailable"
        }
    }
}
