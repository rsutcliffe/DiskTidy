import AppKit
import SwiftUI
import UserNotifications

/// A crowded or notched menu bar can hide the icon, so opening the app must also show the window.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static let reopen = Notification.Name("DiskTidyReopen")
    static let openItem = Notification.Name("DiskTidyOpenItem")
    /// Held until the menu bar label exists, for a click that launches the app.
    @MainActor static var requestedItem: String?

    @MainActor static func open(itemID: String) {
        requestedItem = itemID
        NotificationCenter.default.post(name: openItem, object: nil)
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
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Label(text, systemImage: "internaldrive").labelStyle(.titleAndIcon)
            .task {
                if !AppDelegate.launchedAtLogin { show() }
                openRequested()
            }
            .onReceive(NotificationCenter.default.publisher(for: AppDelegate.openItem)) { _ in openRequested() }
            .onReceive(NotificationCenter.default.publisher(for: AppDelegate.reopen)) { _ in show() }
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
    @State private var model = AppModel()
    @State private var monitor = MonitorModel()

    init() {
        // Menu bar app: no Dock icon, also when launched with `swift run`.
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView().environment(monitor)
        } label: {
            MenuBarLabel(text: monitor.freeLabel, model: model)
        }
        .menuBarExtraStyle(.window)

        Window("Disk Tidy", id: "main") {
            ContentView()
                .environment(model)
                .environment(monitor)
                .frame(minWidth: 900, minHeight: 600)
        }
        .windowResizability(.contentMinSize)
    }
}
