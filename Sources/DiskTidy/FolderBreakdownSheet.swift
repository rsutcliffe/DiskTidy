import AppKit
import DiskTidyCore
import SwiftUI

/// Read-only sheet for drilling into any folder and seeing where its space goes.
struct FolderBreakdownSheet: View {
    let initialPath: String
    @Environment(\.dismiss) private var dismiss
    @State private var stack: [String]
    @State private var children: [FolderChild] = []
    @State private var loading = false

    init(initialPath: String) {
        self.initialPath = initialPath
        _stack = State(initialValue: [initialPath])
    }

    private var currentPath: String {
        stack.last ?? initialPath
    }

    private var folderName: String {
        let name = URL(fileURLWithPath: currentPath).lastPathComponent
        return name.isEmpty ? currentPath : name
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(width: 580, height: 480)
        .task(id: currentPath) {
            loading = true
            let path = currentPath
            let loaded = await Task.detached(priority: .userInitiated) {
                SystemStorage.folderBreakdown(at: path, maxItems: 30)
            }.value
            guard !Task.isCancelled else { return }
            children = loaded
            loading = false
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if stack.count > 1 {
                Button {
                    stack.removeLast()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(folderName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text((currentPath as NSString).abbreviatingWithTildeInPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 8)

            Button {
                showInFinder(currentPath)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Done") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var content: some View {
        if loading {
            ProgressView("Measuring folder\u{2026}")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if children.isEmpty {
            ContentUnavailableView("Empty or unreadable folder", systemImage: "folder")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let maxSize = max(children.map(\.sizeBytes).max() ?? 0, 1)
            List(children) { child in
                row(for: child, maxSize: maxSize)
            }
            .listStyle(.inset)
        }
    }

    @ViewBuilder
    private func row(for child: FolderChild, maxSize: Int64) -> some View {
        Group {
            if child.isDirectory {
                Button {
                    stack.append(child.path)
                } label: {
                    rowContent(for: child, maxSize: maxSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                rowContent(for: child, maxSize: maxSize)
                    .contentShape(Rectangle())
            }
        }
        .contextMenu {
            Button("Show in Finder") {
                showInFinder(child.path)
            }
            Button("Copy Path") {
                copyPath(child.path)
            }
        }
    }

    private func rowContent(for child: FolderChild, maxSize: Int64) -> some View {
        HStack(spacing: 10) {
            Image(systemName: child.isDirectory ? "folder.fill" : "doc")
                .foregroundStyle(child.isDirectory ? Color.accentColor : .secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(child.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(Format.relative(child.lastModified))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            proportionalBar(for: child.sizeBytes, maxSize: maxSize, isDirectory: child.isDirectory)

            Text(Format.bytes(child.sizeBytes))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .trailing)

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .opacity(child.isDirectory ? 1 : 0)
        }
        .padding(.vertical, 2)
    }

    private func proportionalBar(for sizeBytes: Int64, maxSize: Int64, isDirectory: Bool) -> some View {
        let ratio = maxSize > 0 ? min(1.0, max(0.0, Double(sizeBytes) / Double(maxSize))) : 0.0
        let barWidth: CGFloat = 90
        let fillWidth = sizeBytes > 0 ? max(3, barWidth * ratio) : 0
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(.quaternary)
            Capsule()
                .fill(isDirectory ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(0.55))
                .frame(width: fillWidth)
        }
        .frame(width: barWidth, height: 6)
        .accessibilityHidden(true)
    }

    private func showInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
}
