import Foundation

/// Abstraction over running command-line tools so scanners and actions can be unit-tested deterministically.
public protocol ShellRunning: Sendable {
    func find(_ tool: String) -> String?
    @discardableResult
    func run(_ executable: String, _ args: [String], stdoutTo file: FileHandle?, stdinFrom input: FileHandle?, timeout: TimeInterval) -> Shell.Result
}

public extension ShellRunning {
    @discardableResult
    func run(_ executable: String, _ args: [String], timeout: TimeInterval = 120) -> Shell.Result {
        run(executable, args, stdoutTo: nil, stdinFrom: nil, timeout: timeout)
    }
}

/// Default `ShellRunning` implementation backed by `Shell`.
public struct SystemShell: ShellRunning {
    public init() {}
    public func find(_ tool: String) -> String? { Shell.find(tool) }
    @discardableResult
    public func run(_ executable: String, _ args: [String], stdoutTo file: FileHandle?, stdinFrom input: FileHandle?, timeout: TimeInterval) -> Shell.Result {
        Shell.run(executable, args, stdoutTo: file, stdinFrom: input, timeout: timeout)
    }
}

/// Runs command-line tools (docker, colima, pgrep) without a shell, so
/// names and paths are never interpreted as shell syntax.
public enum Shell {
    public struct Result: Sendable {
        public var status: Int32
        public var stdout: String
        public var stderr: String
        public var timedOut = false
        public var ok: Bool { status == 0 }
    }

    /// Common install locations, since apps launched from Finder get a minimal PATH.
    public static let searchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    public static func find(_ tool: String) -> String? {
        for dir in searchPaths {
            let p = dir + "/" + tool
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (searchPaths + [env["PATH"] ?? ""]).joined(separator: ":")
        return env
    }

    /// Limit for commands that move gigabytes or walk the whole disk.
    public static let longTimeout: TimeInterval = 3600

    /// A command still running after `timeout` seconds is stopped and reports failure with no output.
    @discardableResult
    public static func run(_ executable: String, _ args: [String], stdoutTo file: FileHandle? = nil,
                           stdinFrom input: FileHandle? = nil,
                           timeout: TimeInterval = 120) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        p.environment = environment
        if let input { p.standardInput = input }
        let outPipe = Pipe(), errPipe = Pipe()
        if let file { p.standardOutput = file } else { p.standardOutput = outPipe }
        p.standardError = errPipe
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch {
            return Result(status: -1, stdout: "", stderr: error.localizedDescription)
        }
        // Read both pipes as data arrives, so neither can fill up and stall the command,
        // and so what has arrived is kept when a child of the command holds a pipe open.
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            let closed = DispatchSemaphore(value: 0)
            func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
            var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
        }
        let out = Box(), err = Box()
        var draining: [(FileHandle, Box)] = []
        func drain(_ pipe: Pipe, into box: Box) {
            let handle = pipe.fileHandleForReading
            draining.append((handle, box))
            handle.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; box.closed.signal() } else { box.append(d) }
            }
        }
        if file == nil { drain(outPipe, into: out) }
        drain(errPipe, into: err)

        let timedOut = exited.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            signalChildren(of: p.processIdentifier)
            p.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut { kill(p.processIdentifier, SIGKILL); exited.wait() }
        }
        // A child of the command can keep a pipe open, so allow only a moment for the rest of the output.
        let grace = DispatchTime.now() + 2
        for (handle, box) in draining {
            _ = box.closed.wait(timeout: grace)
            handle.readabilityHandler = nil
        }
        if timedOut {
            return Result(status: -1, stdout: "", stderr: "Timed out after \(Int(timeout)) seconds.", timedOut: true)
        }
        return Result(status: p.terminationStatus, stdout: out.text, stderr: err.text)
    }

    private static func signalChildren(of pid: Int32) {
        guard let pkill = find("pkill") else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pkill)
        p.arguments = ["-P", String(pid)]
        if (try? p.run()) != nil { p.waitUntilExit() }
    }

    /// True when a Claude Code session appears to be running (terminal, npm or native install,
    /// or the copy embedded in Claude Desktop). Returns true if it cannot tell, so callers stay safe.
    public static func isClaudeCodeRunning() -> Bool {
        guard let pgrep = find("pgrep") else { return true }
        let pattern = "(^|/)claude( |$)|/claude/versions/|@anthropic-ai/claude-code|/claude-code/[^ ]*/claude"
        // -a: macOS pgrep otherwise skips our own parent processes.
        // Only status 1 means "no match"; an error or a timeout must not read as "not running".
        return run(pgrep, ["-a", "-f", pattern], timeout: 10).status != 1
    }

    /// Command lines that are downloading packages, and a self-hosted runner's job process.
    static let installPattern = "(^|/)(npm|npm-cli\\.js|pnpm|pnpm\\.c?js|yarn|yarn\\.js|bun) +((--dir|--prefix|-C) +[^ ]+ +|--?[^ ]+ +)*(install|i|ci|add|update|up)( |$)"
        + "|(^|/)(uv|pip|pip3) +(--?[^ ]+ +)*(sync|add|install|pip install|lock)( |$)"
        + "|(^|/)python3? +-m +pip +(install|download|wheel)( |$)"
        + "|(^|/)brew(\\.rb)? +(install|upgrade|reinstall|fetch)( |$)"
        + "|(^|/)(cargo +(build|install|fetch|update)|go +(build|get|mod)|pod +(install|update)|gradle|gradlew|swift +package +(resolve|update))( |$)"
        + "|(^|/)(pnpm|yarn)$|Runner\\.Worker"

    /// True when a package install or CI job appears to be running, or when that cannot be told.
    public static func isInstallRunning() -> Bool {
        guard let pgrep = find("pgrep") else { return true }
        return run(pgrep, ["-a", "-f", installPattern], timeout: 10).status != 1
    }

    /// True when a Docker image build appears to be running, or when that cannot be told.
    public static func isDockerBuildRunning() -> Bool {
        guard let pgrep = find("pgrep") else { return true }
        let pattern = "(^|/)docker +(build|buildx +build)( |$)|(^|/)docker-buildx +build( |$)"
        return run(pgrep, ["-a", "-f", pattern], timeout: 10).status != 1
    }

    /// True when a process with exactly this name is running, or when that cannot be told.
    public static func isRunning(processNamed name: String) -> Bool {
        guard let pgrep = find("pgrep") else { return true }
        return run(pgrep, ["-a", "-x", name], timeout: 10).status != 1
    }
}
