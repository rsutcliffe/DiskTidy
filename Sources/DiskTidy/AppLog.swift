import Foundation
import OSLog

/// Structured OSLog categories for Disk Tidy subsystems.
enum AppLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "local.disktidy"
    static let scan = Logger(subsystem: subsystem, category: "scan")
    static let clean = Logger(subsystem: subsystem, category: "clean")
    static let backup = Logger(subsystem: subsystem, category: "backup")
    static let restore = Logger(subsystem: subsystem, category: "restore")
    static let monitor = Logger(subsystem: subsystem, category: "monitor")
    static let ui = Logger(subsystem: subsystem, category: "ui")
}
