import Foundation

public enum Format {
    /// `~`-shortened path. NSString.abbreviatingWithTildeInPath does not exist on Linux.
    public static func tilde(_ path: String, home: String = NSHomeDirectory()) -> String {
        path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// "9.24 GB", "234.0 MB", "160 KB" in decimal units, as Finder and System Settings show them.
    public static func bytes(_ b: Int64) -> String {
        let v = Double(b)
        if v >= 1e12 { return String(format: "%.2f TB", v / 1e12) }
        if v >= 1e9 { return String(format: "%.2f GB", v / 1e9) }
        if v >= 1e6 { return String(format: "%.1f MB", v / 1e6) }
        return String(format: "%.0f KB", v / 1e3)
    }

    /// "3 days ago", "yesterday", "just now" in UK English.
    public static func relative(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "unknown" }
        let secs = Int(now.timeIntervalSince(date))
        if secs < 0 { return "just now" }
        let mins = secs / 60, hours = mins / 60, days = hours / 24
        func n(_ v: Int, _ unit: String) -> String { "\(v) \(unit)\(v == 1 ? "" : "s") ago" }
        if mins < 1 { return "just now" }
        if hours < 1 { return n(mins, "minute") }
        if days < 1 { return n(hours, "hour") }
        if days == 1 { return "yesterday" }
        if days < 14 { return n(days, "day") }
        if days < 60 { return n(days / 7, "week") }
        if days < 730 { return n(days / 30, "month") }
        return n(days / 365, "year")
    }

    /// "16 Oct 2026, 09:01"
    public static func date(_ date: Date?) -> String {
        guard let date else { return "unknown" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "d MMM yyyy, HH:mm"
        return f.string(from: date)
    }

    /// Parses Docker's decimal sizes such as "1.26GB", "604MB", "89.3kB".
    public static func dockerSize(_ s: String) -> Int64 {
        let t = s.trimmingCharacters(in: .whitespaces)
        let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("kB", 1e3), ("KB", 1e3), ("B", 1)]
        for (u, m) in units where t.hasSuffix(u) {
            return Int64((Double(t.dropLast(u.count)) ?? 0) * m)
        }
        return 0
    }
}
