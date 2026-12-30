import Foundation

/// Finds unused Docker images and volumes inside Colima. Nothing a running or
/// stopped container uses is ever offered.
public struct DockerScanner {
    /// A stopped stack (`supabase stop`) leaves its database volume looking unused, so these are never deleted.
    public static func volumeSafety(_ name: String) -> Safety {
        let n = name.lowercased()
        return ["supabase", "_db", "postgres", "mysql", "redis"].contains { n.contains($0) } ? .moveOnly : .backupFirst
    }

    public let docker: String?
    public let shell: any ShellRunning

    public init(docker: String? = Shell.find("docker"), shell: any ShellRunning = SystemShell()) {
        self.docker = docker; self.shell = shell
    }

    public enum Status: Equatable, Sendable { case notInstalled, notRunning, ready }

    public func status() -> Status {
        guard let docker else { return .notInstalled }
        return shell.run(docker, ["info", "--format", "{{.ServerVersion}}"]).ok ? .ready : .notRunning
    }

    public func scan() -> [CleanupItem] {
        scan(categories: [.dockerImages, .dockerVolumes, .dockerBuildCache, .dockerContainers])
    }

    public func scan(categories: Set<ItemCategory>) -> [CleanupItem] {
        guard let docker, status() == .ready else { return [] }
        let needsDF = categories.contains(.dockerImages) || categories.contains(.dockerVolumes)
        let usage = needsDF ? shell.run(docker, ["system", "df", "-v"]).stdout : ""
        var out: [CleanupItem] = []
        if categories.contains(.dockerImages) { out += unusedImages(docker, unique: Self.parseUniqueImageSizes(usage)) }
        if categories.contains(.dockerVolumes) { out += unusedVolumes(docker, usage: usage) }
        if categories.contains(.dockerBuildCache) { out += buildCache(docker) }
        if categories.contains(.dockerContainers) { out += stoppedContainers(docker) }
        return out
    }

    /// What each image alone takes up, keyed by short image id, from `docker system df -v`.
    static func parseUniqueImageSizes(_ text: String) -> [String: Int64] {
        var sizes: [String: Int64] = [:]
        var inImages = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("Images space usage") { inImages = true; continue }
            if line.hasPrefix("Containers space usage") { break }
            guard inImages else { continue }
            // REPOSITORY TAG ID <created, several words> SIZE SHARED UNIQUE CONTAINERS
            let cols = line.split(separator: " ").map(String.init)
            if cols.count >= 7, cols[2].count == 12, cols[2].allSatisfy(\.isHexDigit) {
                sizes[cols[2]] = Format.dockerSize(cols[cols.count - 2])
            }
        }
        return sizes
    }

    // MARK: Build cache

    func buildCache(_ docker: String) -> [CleanupItem] {
        let r = shell.run(docker, ["system", "df", "--format", "{{json .}}"])
        guard r.ok else { return [] }
        for line in r.stdout.split(separator: "\n") {
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  o["Type"] as? String == "Build Cache" else { continue }
            let size = Format.dockerSize((o["Reclaimable"] as? String ?? "0B").split(separator: " ").first.map(String.init) ?? "0B")
            guard size > 0 else { return [] }
            return [CleanupItem(
                id: "buildcache", category: .dockerBuildCache, kind: .dockerBuildCache, title: "Docker build cache",
                paths: [], sizeBytes: size, lastAccessed: nil, lastModified: nil,
                contents: "Intermediate layers kept from earlier image builds.",
                whySafe: "The next build makes them again, more slowly the first time.",
                safety: .safe, location: "Docker build cache")]
        }
        return []
    }

    // MARK: Stopped containers

    func stoppedContainers(_ docker: String) -> [CleanupItem] {
        let r = shell.run(docker, ["ps", "-a", "-s", "--no-trunc",
                                   "--filter", "status=exited", "--filter", "status=dead",
                                   "--format", "{{json .}}"])
        guard r.ok else { return [] }
        return Self.parseStoppedContainers(r.stdout)
    }

    static func parseStoppedContainers(_ stdout: String) -> [CleanupItem] {
        var out: [CleanupItem] = []
        for line in stdout.split(separator: "\n") {
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let id = o["ID"] as? String, !id.isEmpty else { continue }
            let name = (o["Names"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? String(id.prefix(12))
            let image = o["Image"] as? String ?? "unknown image"
            let status = o["Status"] as? String ?? "Exited"
            let created = (o["CreatedAt"] as? String).flatMap(Self.parseDockerDate)
            // Size field looks like "145MB (virtual 512MB)" -> take writable layer before space.
            let rawSize = (o["Size"] as? String ?? "0B").split(separator: " ").first.map(String.init) ?? "0B"
            let size = Format.dockerSize(rawSize)
            guard size >= 10_000_000 else { continue }
            out.append(CleanupItem(
                id: "container:" + id, category: .dockerContainers, kind: .dockerContainer(id: id, name: name),
                title: name, paths: [], sizeBytes: size, lastAccessed: nil, lastModified: created,
                contents: "Stopped container from image \(image) (\(status)). Holding \(Format.bytes(size)) of writable layer and logs.",
                whySafe: "Removing deletes this stopped container's filesystem changes and logs. Named volumes stay untouched.",
                safety: .checkFirst, location: "Docker container \(String(id.prefix(12)))"))
        }
        return out.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    // MARK: Images

    func unusedImages(_ docker: String, unique: [String: Int64] = [:]) -> [CleanupItem] {
        // Image IDs used by any container, running or stopped. If Docker cannot answer
        // reliably, offer no images at all rather than risk offering one in use.
        let ps = shell.run(docker, ["ps", "-aq"])
        guard ps.ok else { return [] }
        let containers = ps.stdout.split(separator: "\n").map(String.init)
        var used = Set<String>()
        if !containers.isEmpty {
            let r = shell.run(docker, ["inspect", "--format", "{{.Image}}"] + containers)
            guard r.ok else { return [] }
            used = Set(r.stdout.split(separator: "\n").map(String.init))
            guard used.count > 0 else { return [] }
        }
        let list = shell.run(docker, ["image", "ls", "--no-trunc", "--format", "{{json .}}"])
        guard list.ok else { return [] }

        // `image ls` gives one row per tag, so gather tags per image ID.
        var order: [String] = []
        var rows: [String: (refs: [String], repo: String, size: Int64, created: Date?)] = [:]
        for line in list.stdout.split(separator: "\n") {
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let id = o["ID"] as? String, !used.contains(id) else { continue }
            let repo = o["Repository"] as? String ?? "<none>"
            let tag = o["Tag"] as? String ?? "<none>"
            if rows[id] == nil {
                order.append(id)
                rows[id] = ([], repo, Format.dockerSize(o["Size"] as? String ?? "0"),
                            (o["CreatedAt"] as? String).flatMap(Self.parseDockerDate))
            }
            if repo != "<none>" && tag != "<none>" { rows[id]!.refs.append("\(repo):\(tag)") }
        }
        // Every tag on this Mac, including images in use, to tell whether a newer one is here.
        var tags: [String: [String]] = [:]
        for line in list.stdout.split(separator: "\n") {
            if let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
               let repo = o["Repository"] as? String, let tag = o["Tag"] as? String { tags[repo, default: []].append(tag) }
        }
        return order.compactMap { id in
            guard let row = rows[id] else { return nil }
            let name = row.refs.first ?? String(id.prefix(19))
            let more = row.refs.count > 1 ? " Also tagged \(row.refs.dropFirst().joined(separator: ", "))." : ""
            let tag = row.refs.first.flatMap { $0.split(separator: ":").last }.map(String.init) ?? ""
            let newer = Self.newerTag(than: tag, in: tags[row.repo] ?? []).map { " You also have the newer \($0)." } ?? ""
            return CleanupItem(
                id: "image:" + id, category: .dockerImages, kind: .dockerImage(id: id, refs: row.refs), title: name,
                paths: [], sizeBytes: unique[String(id.dropFirst("sha256:".count).prefix(12))] ?? row.size,
                backupSizeBytes: row.size, lastAccessed: nil, lastModified: row.created,
                contents: Self.describeImage(row.repo) + newer + more + " Size shown is what this image alone takes up. Layers it shares are freed only when every image using them has gone.",
                whySafe: "No container uses this image, running or stopped. If a project needs it again, Docker downloads it automatically.",
                safety: .safe, location: "Docker image \(String(id.prefix(19)))")
        }
    }

    static func describeImage(_ repo: String) -> String {
        let r = repo.lowercased()
        let supabase: [(String, String)] = [
            ("storage-api", "Supabase's file storage service."), ("gotrue", "Supabase's sign-in and authentication service."),
            ("postgrest", "Supabase's automatic REST API for Postgres."), ("realtime", "Supabase's live-updates service."),
            ("studio", "Supabase Studio, the local dashboard."), ("logflare", "Supabase's logging service."),
            ("edge-runtime", "Supabase's edge functions runtime."), ("postgres-meta", "Supabase's database management API."),
            ("postgres", "Supabase's Postgres database engine."), ("mailpit", "Supabase's local test mail server."),
            ("imgproxy", "Supabase's image resizing service."), ("kong", "Supabase's API gateway."),
            ("vector", "Supabase's log collector."),
        ]
        if r.contains("supabase") {
            return supabase.first { r.contains($0.0) }?.1 ?? "A Supabase service."
        }
        if r.contains("pgvector") { return "Postgres with the pgvector extension, for vector search." }
        if r.hasPrefix("postgres") { return "The Postgres database engine (the program, not your data)." }
        if r.hasPrefix("node") { return "A Node.js runtime image used to build or run JavaScript projects." }
        if r.hasPrefix("python") { return "A Python runtime image." }
        if r.hasPrefix("redis") { return "The Redis in-memory data store (the program, not your data)." }
        return "A Docker image: a downloaded program and its system files."
    }

    /// The highest version tag above `tag`. Tags that are not version numbers are never compared.
    static func newerTag(than tag: String, in others: [String]) -> String? {
        func isVersion(_ t: String) -> Bool { t.drop { $0 == "v" }.first?.isNumber == true }
        guard isVersion(tag) else { return nil }
        return others.filter { isVersion($0) && $0.compare(tag, options: .numeric) == .orderedDescending }
            .max { $0.compare($1, options: .numeric) == .orderedAscending }
    }

    // MARK: Volumes

    static func isAnonymous(_ name: String) -> Bool {
        name.count == 64 && name.allSatisfy { $0.isHexDigit }
    }

    /// Volume sizes from the text table in `docker system df -v`.
    static func parseVolumeSizes(_ text: String) -> [String: Int64] {
        var sizes: [String: Int64] = [:]
        var inVolumes = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("Local Volumes space usage") { inVolumes = true; continue }
            if inVolumes {
                if line.hasPrefix("Build cache") || line.hasPrefix("Build Cache") { break }
                let cols = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                if cols.count >= 3, cols[0] != "VOLUME" { sizes[cols[0]] = Format.dockerSize(cols[cols.count - 1]) }
            }
        }
        return sizes
    }

    func unusedVolumes(_ docker: String, usage: String) -> [CleanupItem] {
        let names = shell.run(docker, ["volume", "ls", "-q", "--filter", "dangling=true"]).stdout
            .split(separator: "\n").map(String.init)
        guard !names.isEmpty else { return [] }
        let sizes = Self.parseVolumeSizes(usage)
        var meta: [String: [String: Any]] = [:]
        if let data = shell.run(docker, ["volume", "inspect"] + names).stdout.data(using: .utf8),
           let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            for v in arr { if let n = v["Name"] as? String { meta[n] = v } }
        }
        return names.map { name in
            let m = meta[name] ?? [:]
            let created = (m["CreatedAt"] as? String).flatMap(Self.parseDockerDate)
            let labels = m["Labels"] as? [String: String] ?? [:]
            let anonymous = Self.isAnonymous(name)
            var contents: String
            if let proj = labels["com.docker.compose.project"] {
                contents = "Data left by the Docker Compose project \u{201C}\(proj)\u{201D}."
            } else if name.hasPrefix("supabase_") {
                let parts = name.split(separator: "_").map(String.init)
                let service = parts.count > 2 ? parts[1...].dropLast().joined(separator: " ") : "service"
                contents = "Supabase \(service) data for the project \u{201C}\(parts.last ?? "")\u{201D}."
                if name.hasPrefix("supabase_db_") { contents = "The local Supabase DATABASE for the project \u{201C}\(parts.last ?? "")\u{201D}." }
            } else if anonymous {
                contents = "An unnamed volume left behind by a container that has since been removed. Some images, such as postgres, keep their database in one of these."
            } else {
                contents = "A named Docker volume no container is using."
            }
            let why = anonymous
                ? "No container uses it. It may still hold an old database, so moving it to a backup is recommended over deleting."
                : "No container uses it, but a named volume can hold a project's database. Move it to a backup unless you are certain."
            return CleanupItem(
                id: "volume:" + name, category: .dockerVolumes, kind: .dockerVolume(name: name),
                title: anonymous ? "Unnamed volume \(name.prefix(12))…" : name, paths: [],
                sizeBytes: sizes[name] ?? 0, lastAccessed: nil, lastModified: created,
                contents: contents, whySafe: why, safety: Self.volumeSafety(name), location: "Docker volume \(name)")
        }
    }

    /// An image that has `tar` with gzip support, for reading and writing volumes. A local one
    /// is preferred so a backup does not depend on downloading `alpine`. Returns `(image, local)`.
    static func tarImage(_ docker: String) -> String {
        resolveTarImage(docker).image
    }

    static func resolveTarImage(_ docker: String) -> (image: String, isLocal: Bool) {
        func hasTarGzip(_ image: String) -> Bool {
            Shell.run(docker, ["run", "--rm", "--pull", "never", "--network", "none", "--entrypoint", "tar",
                               image, "czf", "/dev/null", "/dev/null"], timeout: 30).ok
        }
        if Shell.run(docker, ["image", "inspect", "alpine"]).ok, hasTarGzip("alpine") { return ("alpine", true) }
        let local = Shell.run(docker, ["image", "ls", "--format", "{{.Repository}}:{{.Tag}}"]).stdout
            .split(separator: "\n").map(String.init).filter { !$0.contains("<none>") }
        if let found = local.first(where: hasTarGzip) { return (found, true) }
        return ("alpine", false)
    }

    static func parseDockerDate(_ s: String) -> Date? {
        // "2026-09-03 10:15:22 +0100 BST" or ISO 8601 "2026-09-03T09:15:22Z"
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: s) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        let trimmed = s.split(separator: " ").prefix(3).joined(separator: " ")
        return f.date(from: trimmed)
    }
}
