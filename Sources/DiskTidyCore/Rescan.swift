import Foundation

/// The items an action must check again, without walking everything else.
public enum Rescan {
    /// What is left of a list once those items are gone. Erasing a simulator takes its wallpaper cache with it.
    public static func remaining(_ items: [CleanupItem], after done: Set<String>) -> [CleanupItem] {
        items.filter { item in !done.contains(item.id) && !done.contains { item.id.hasPrefix($0 + "#") } }
    }

    public static func current(for chosen: [CleanupItem], home: String = NSHomeDirectory(),
                               rules: TranscriptRules = TranscriptRules(),
                               docker: DockerScanner = DockerScanner()) -> [CleanupItem] {
        let wanted = Set(chosen.map(\.category))
        let claude = ClaudeScanner(home: home, rules: rules)
        let dev = DeveloperScanner(home: home)
        var out: [CleanupItem] = []
        if wanted.contains(.vmImage) { out += claude.scanVM() }
        if wanted.contains(.sessionData) { out += claude.scanSessionData() }
        if wanted.contains(.appCache) { out += claude.scanCaches() }
        if wanted.contains(.appLogs) { out += claude.scanLogs() }
        if wanted.contains(.codeTranscripts) { out += claude.scanTranscripts().0 }
        if wanted.contains(.codeDebug) { out += claude.scanDebug() }
        if wanted.contains(.simulator) || wanted.contains(.simulatorCache) {
            out += dev.scanSimulators()
            out += dev.scanUnavailableSimulators()
        }
        if wanted.contains(.simulatorRuntime) { out += dev.scanSimulatorRuntimes() }
        if wanted.contains(.xcodeData) { out += dev.scanXcode() }
        if wanted.contains(.packageCache) { out += dev.scanPackageCaches() }
        if wanted.contains(.editorCache) { out += dev.scanEditorCaches() }
        if wanted.contains(.aiCache) { out += dev.scanAICaches() }
        if wanted.contains(.colimaDisk) { out += dev.scanColimaDisks() }
        let dockerWanted = wanted.intersection([.dockerImages, .dockerVolumes, .dockerBuildCache, .dockerContainers])
        if !dockerWanted.isEmpty { out += docker.scan(categories: dockerWanted) }
        return out.filter { $0.sizeBytes > 0 }
    }
}
