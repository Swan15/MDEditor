import Foundation

/// Runs a POSIX `sh` script somewhere (on an SSH host in the app; locally
/// in tests) and returns its stdout. Non-zero exit throws `RemoteError`.
protocol RemoteCommandRunner: Sendable {
    func run(script: String, input: Data?) async throws -> Data
}

/// Failures surfaced to the user (sidebar status line / alerts).
enum RemoteError: LocalizedError, Equatable {
    case connectionFailed(String)
    case folderNotFound(String)
    case commandFailed(status: Int32, message: String)
    case unexpectedOutput
    case timedOut

    var errorDescription: String? {
        switch self {
        case .connectionFailed(let detail):
            return detail.isEmpty ? "Couldn’t connect over SSH." : "Couldn’t connect over SSH: \(detail)"
        case .folderNotFound(let path):
            return "The folder “\(path)” doesn’t exist on the server."
        case .commandFailed(_, let message):
            return message.isEmpty ? "The remote command failed." : message
        case .unexpectedOutput:
            return "The server sent an unexpected reply."
        case .timedOut:
            return "The server took too long to answer."
        }
    }
}

/// Runs scripts on an SSH host through the system `/usr/bin/ssh`, so the
/// user's `~/.ssh/config` aliases, keys and Tailscale SSH work unchanged.
///
/// Sandbox notes: ssh runs as our (sandboxed) child. It reads `~/.ssh`
/// through the read-only `home-relative-path` exception; anything it must
/// WRITE (newly accepted host keys, the connection-sharing socket) is
/// pointed into the app container. Batch mode: no password or passphrase
/// prompts — key, agent or Tailscale auth only.
struct SSHTransport: RemoteCommandRunner {
    let host: String
    var timeout: TimeInterval = 120

    func run(script: String, input: Data?) async throws -> Data {
        guard RemoteLocation.isValidHost(host) else { throw RemoteError.connectionFailed("Invalid host “\(host)”.") }
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/ssh"),
            arguments: Self.options() + ["--", host, "sh -c " + RemoteScripts.quote(script)],
            input: input,
            timeout: timeout
        )
        return try Self.check(result, path: nil)
    }

    /// Maps an exit status to the user-facing error.
    static func check(_ result: ProcessRunner.Result, path: String?) throws -> Data {
        let message = String(decoding: result.stderr, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") }
            .joined(separator: " ")
        switch result.status {
        case 0: return result.stdout
        case 255: throw RemoteError.connectionFailed(message)
        case RemoteScripts.folderNotFoundStatus: throw RemoteError.folderNotFound(path ?? "")
        default: throw RemoteError.commandFailed(status: result.status, message: message)
        }
    }

    /// Command-line options (they take precedence over `~/.ssh/config`).
    static func options() -> [String] {
        let state = stateDirectory()
        var options = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=15",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "StrictHostKeyChecking=accept-new",
            // New host keys land in the container; the user's own
            // known_hosts is still trusted (read-only). `~` is the real
            // home for ssh (it resolves via getpwuid, not $HOME).
            "-o", "UserKnownHostsFile=\(state.appendingPathComponent("known_hosts").path) ~/.ssh/known_hosts",
            "-o", "LogLevel=ERROR",
        ]
        // Connection sharing keeps syncs fast; the socket path must fit
        // sun_path (104 bytes, ssh adds a 17-char temp suffix).
        let socket = state.appendingPathComponent("cm-%C").path
        if socket.utf8.count + 40 + 17 < 104 {
            options += ["-o", "ControlMaster=auto", "-o", "ControlPath=\(socket)", "-o", "ControlPersist=120"]
        } else if let short = shortSocketPath() {
            options += ["-o", "ControlMaster=auto", "-o", "ControlPath=\(short)", "-o", "ControlPersist=120"]
        } else {
            options += ["-o", "ControlMaster=no", "-o", "ControlPath=none"]
        }
        return options
    }

    /// Container-local folder for ssh's writable state. No spaces allowed
    /// (ssh splits `UserKnownHostsFile` on whitespace), hence tmp, not
    /// Application Support.
    static func stateDirectory() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ssh", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// `%C` is a 40-char hash; when that doesn't fit, `%h-%p` usually does.
    private static func shortSocketPath() -> String? {
        let path = stateDirectory().appendingPathComponent("%r@%h-%p").path
        return path.utf8.count + 30 + 17 < 104 ? path : nil
    }

    /// The real (non-container) home folder: sandboxed `NSHomeDirectory()`
    /// points into the container.
    static var realHomeDirectory: URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Host aliases from `~/.ssh/config` (empty when unreadable).
    static func configuredHosts() -> [String] {
        let config = realHomeDirectory.appendingPathComponent(".ssh/config")
        guard let text = try? String(contentsOf: config, encoding: .utf8) else { return [] }
        return SSHConfigHosts.parse(text)
    }
}

/// Runs `sh -c` locally (tests drive the real remote scripts against a
/// temp folder through this).
struct LocalShellRunner: RemoteCommandRunner {
    func run(script: String, input: Data?) async throws -> Data {
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script],
            input: input,
            timeout: 60
        )
        return try SSHTransport.check(result, path: nil)
    }
}

/// Minimal async `Process` wrapper: feeds stdin, collects stdout/stderr
/// concurrently (no pipe-buffer deadlock), enforces a timeout.
enum ProcessRunner {
    struct Result: Sendable {
        var status: Int32
        var stdout: Data
        var stderr: Data
    }

    static func run(executable: URL, arguments: [String], input: Data?, timeout: TimeInterval, currentDirectory: URL? = nil) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try runBlocking(
                        executable: executable,
                        arguments: arguments,
                        input: input,
                        timeout: timeout,
                        currentDirectory: currentDirectory
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private final class Box: @unchecked Sendable {
        var data = Data()
        var timedOut = false
    }

    private static func runBlocking(executable: URL, arguments: [String], input: Data?, timeout: TimeInterval, currentDirectory: URL?) throws -> Result {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()

        let group = DispatchGroup()
        let errBox = Box()
        let outBox = Box()
        group.enter()
        DispatchQueue.global().async {
            errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        DispatchQueue.global().async {
            if let input, !input.isEmpty {
                try? stdinPipe.fileHandleForWriting.write(contentsOf: input)
            }
            try? stdinPipe.fileHandleForWriting.close()
        }
        let timer = DispatchWorkItem { [weak process] in
            guard let process, process.isRunning else { return }
            outBox.timedOut = true
            process.terminate()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        group.wait()
        process.waitUntilExit()
        timer.cancel()
        if outBox.timedOut { throw RemoteError.timedOut }
        return Result(status: process.terminationStatus, stdout: outBox.data, stderr: errBox.data)
    }
}
