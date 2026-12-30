import AppKit
import SwiftUI
import UserNotifications

/// A crowded or notched menu bar can hide the icon, so opening the app must also show the window.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static let reopen = Notification.Name("DiskTidyReopen")
    static let openItem = Notification.Name("DiskTidyOpenItem")
    static let openFolder = Notification.Name("DiskTidyOpenFolder")
    static let focusSearch = Notification.Name("DiskTidyFocusSearch")
    /// Held until the menu bar label exists, for a click that launches the app.
    @MainActor static var requestedItem: String?
    @MainActor static var requestedFolder: String?

    @MainActor static func open(itemID: String) {
        requestedItem = itemID
        NotificationCenter.default.post(name: openItem, object: nil)
    }

    @MainActor static func inspectFolder(path: String) {
        requestedFolder = path
        NotificationCenter.default.post(name: openFolder, object: nil)
    }

    /// Opening the app shows the window; being started at login does not.
    @MainActor static var launchedAtLogin = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        Self.launchedAtLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        // Notifications need the bundled app, not `swift run`.
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.content.userInfo["item"] as? String
        await MainActor.run {
            if let id { Self.open(itemID: id) } else { NotificationCenter.default.post(name: Self.reopen, object: nil) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        NotificationCenter.default.post(name: Self.reopen, object: nil)
        return true
    }
}

struct MenuBarLabel: View {
    let text: String
    let isLow: Bool
    let measuring: Bool
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isLow ? "exclamationmark.triangle.fill" : (measuring ? "arrow.triangle.2.circlepath" : "internaldrive"))
                .symbolRenderingMode(isLow ? .multicolor : .monochrome)
            Text(text).monospacedDigit()
        }
        .task {
            if !AppDelegate.launchedAtLogin { show() }
            openRequested()
        }
        .onReceive(NotificationCenter.default.publisher(for: AppDelegate.openItem)) { _ in openRequested() }
        .onReceive(NotificationCenter.default.publisher(for: AppDelegate.openFolder)) { _ in openRequestedFolder() }
        .onReceive(NotificationCenter.default.publisher(for: AppDelegate.reopen)) { _ in show() }
    }

    private func openRequestedFolder() {
        guard let path = AppDelegate.requestedFolder else { return }
        AppDelegate.requestedFolder = nil
        show()
        model.breakdownPath = path
    }

    private func openRequested() {
        guard let id = AppDelegate.requestedItem else { return }
        AppDelegate.requestedItem = nil
        show()
        Task { await model.open(itemID: id) }
    }

    private func show() {
        openWindow(id: "main")
        NSApp.activate()
    }
}

@main
struct DiskTidyApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model: AppModel
    @State private var monitor: MonitorModel
    @State private var externalDrives: ExternalDrives

    init() {
        // Menu bar app: no Dock icon, also when launched with `swift run`.
        NSApplication.shared.setActivationPolicy(.accessory)
        let monitor = MonitorModel()
        let model = AppModel()
        let drives = ExternalDrives()
        model.onItemsRemoved = { removed in
            Task { await monitor.forget(removed) }
        }
        drives.onKnownBackupDriveMounted = { drive in
            monitor.notifyBackupDriveMounted(drive: drive, eligibleBytes: model.backupEligibleBytes)
        }
        _monitor = State(initialValue: monitor)
        _model = State(initialValue: model)
        _externalDrives = State(initialValue: drives)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environment(monitor)
                .environment(model)
        } label: {
            MenuBarLabel(text: monitor.freeLabel,
                         isLow: monitor.free < model.preferences.lowFreeBytes,
                         measuring: monitor.measuring,
                         model: model)
        }
        .menuBarExtraStyle(.window)

        Window("Disk Tidy", id: "main") {
            ContentView()
                .environment(model)
                .environment(monitor)
                .frame(minWidth: 960, minHeight: 620)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Rescan") { Task { await model.scan() } }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(model.scanning || model.working)
                Button("Find\u{2026}") {
                    NotificationCenter.default.post(name: AppDelegate.focusSearch, object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)
            }
        }

        Settings {
            SettingsView().environment(model)
        }
    }
}
