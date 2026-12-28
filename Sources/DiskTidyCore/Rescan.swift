import Foundation

/// The items an action must check again, without walking everything else.
public enum Rescan {
    public static func current(for chosen: [CleanupItem], home: String = NSHomeDirectory(),
                               rules: TranscriptRules = TranscriptRules(),
                               docker: DockerScanner = DockerScanner()) -> [CleanupItem] {
        let wanted = Set(chosen.map(\.category))
        let claude = ClaudeScanner(home: home, rules: rules)
        var out: [CleanupItem] = []
        if wanted.contains(.vmImage) { out += claude.scanVM() }
        if wanted.contains(.sessionData) { out += claude.scanSessionData() }
        if wanted.contains(.appCache) { out += claude.scanCaches() }
        if wanted.contains(.appLogs) { out += claude.scanLogs() }
        if wanted.contains(.codeTranscripts) { out += claude.scanTranscripts().0 }
        if wanted.contains(.codeDebug) { out += claude.scanDebug() }
        if !wanted.isDisjoint(with: Cleaner.developerCategories) { out += DeveloperScanner(home: home).scan() }
        if !wanted.isDisjoint(with: [.dockerImages, .dockerVolumes, .dockerBuildCache]) { out += docker.scan() }
        return out.filter { $0.sizeBytes > 0 }
    }
}
