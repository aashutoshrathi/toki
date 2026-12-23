import Foundation

func shellEscaped(_ value: String) -> String {
    value.replacingOccurrences(of: "'", with: "'\\''")
}

func expandedPath(_ rawPath: String) -> String {
    let path: String
    if rawPath == "~" { path = FileManager.default.homeDirectoryForCurrentUser.path }
    else if rawPath.hasPrefix("~/") {
        path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(String(rawPath.dropFirst(2)))
            .path
    } else {
        path = rawPath
    }
    return (path as NSString).standardizingPath
}

// A login shell (-l) sources .zprofile but not .zshrc, and the version managers most agent CLIs
// are installed through (nvm, fnm, volta, bun, pnpm, mise, asdf) put their shims on PATH from
// .zshrc. Their bin directories are spelled out here so an agent installed that way is still
// found, rather than reported as "command not found" on a machine where the user's own shell
// runs it fine. $HOME is left unexpanded so this can be interpolated into a shell command.
//
// Prepend this to the inherited PATH rather than appending it: these are the known install
// locations, and they should win over whatever an inherited PATH happens to put first. Deliberately
// absent is $HOME/node_modules/.bin, which any stray `npm install` in the home directory creates
// and fills with whatever a dependency shipped.
let agentCommandSearchPath = [
    "$HOME/.local/bin",
    "$HOME/.bun/bin",
    "$HOME/.volta/bin",
    "$HOME/.deno/bin",
    "$HOME/.cargo/bin",
    "$HOME/.npm-global/bin",
    "$HOME/.npm-packages/bin",
    "$HOME/Library/pnpm",
    "$HOME/.local/share/pnpm",
    "$HOME/.local/share/mise/shims",
    "$HOME/.asdf/shims",
    "$HOME/.local/share/fnm/aliases/default/bin",
    "$HOME/Library/Application Support/fnm/aliases/default/bin",
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin"
].joined(separator: ":")

enum SecureStore {
    /// Creates a brand-new file that is owner-only from the instant it exists.
    ///
    /// `FileManager.createFile(contents:attributes:)` writes the bytes first and applies the
    /// attributes afterwards, so the secret is briefly world-readable. `open` applies the mode
    /// atomically at creation instead. The file must not already exist.
    static func createOwnerOnlyFile(at url: URL) throws -> FileHandle {
        let descriptor = open(url.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    static func write(data: Data, to url: URL) throws {
        let resolved = url.resolvingSymlinksInPath()
        let directory = resolved.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(
            ".\(resolved.lastPathComponent).\(UUID().uuidString).tmp"
        )
        // Build the replacement at 0o600 before any bytes exist, so no intermediate state is
        // readable by other accounts.
        do {
            let handle = try createOwnerOnlyFile(at: temporary)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        do {
            if FileManager.default.fileExists(atPath: resolved.path) {
                // replaceItemAt keeps the destination's metadata by default, which would publish
                // the new secret at whatever mode the old file had. Take the replacement's own
                // 0o600 metadata instead, so no moment of the swap is readable by others.
                _ = try FileManager.default.replaceItemAt(
                    resolved,
                    withItemAt: temporary,
                    backupItemName: nil,
                    options: .usingNewMetadataOnly
                )
            } else {
                try FileManager.default.moveItem(at: temporary, to: resolved)
            }
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: resolved.path
            )
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}

// Single place to run a subprocess and capture stdout. Reads the output pipe BEFORE
// waiting on the process: ps/lsof output can exceed the ~64KB pipe buffer, and waiting
// first would deadlock the child against a full, unread pipe.
enum Shell {
    // nil when the process fails to launch OR exits non-zero. Returning partial stdout from a
    // failed run is the dangerous option: sqlite3 streams rows as it produces them, so a query
    // that dies halfway leaves real-looking output behind. Callers treat nil as "couldn't read",
    // which is the truth; they had no way to notice a short answer.
    static func output(
        _ executable: String,
        _ arguments: [String],
        cwd: String? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval = 15
    ) -> String? {
        try? run(executable, arguments, cwd: cwd, environment: environment, throwOnFailure: true, timeout: timeout)
    }

    // Throws LocalizedErrorMessage(failureMessage) if the process can't launch or exits non-zero.
    static func require(
        _ executable: String,
        _ arguments: [String],
        cwd: String? = nil,
        timeout: TimeInterval = 15,
        failureMessage: String
    ) throws -> String {
        do {
            return try run(executable, arguments, cwd: cwd, throwOnFailure: true, timeout: timeout)
        } catch {
            throw LocalizedErrorMessage(failureMessage)
        }
    }

    private struct NonZeroExit: Error {}

    private final class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        private var finished = false
        private let done = DispatchSemaphore(value: 0)

        func append(_ chunk: Data) {
            lock.lock()
            storage.append(chunk)
            lock.unlock()
        }

        func finish() {
            lock.lock()
            let isFirst = !finished
            finished = true
            lock.unlock()
            if isFirst { done.signal() }
        }

        // A descendant can inherit the pipe and hold it open after the child exits, so this
        // drain is bounded: take what arrived and stop waiting for an EOF that may never come.
        func waitForFinish(_ timeout: TimeInterval) -> Data {
            _ = done.wait(timeout: .now() + timeout)
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private static func run(
        _ executable: String,
        _ arguments: [String],
        cwd: String? = nil,
        environment: [String: String]? = nil,
        throwOnFailure: Bool,
        timeout: TimeInterval
    ) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let cwd = cwd, !cwd.isEmpty {
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in override }
        }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        // Read through a readability handler rather than a blocking read on a pool thread: a
        // child that fills the pipe cannot deadlock us, and a stuck read can never consume the
        // shared global queue.
        let handle = output.fileHandleForReading
        let collector = OutputCollector()
        handle.readabilityHandler = { readable in
            let chunk = readable.availableData
            if chunk.isEmpty {
                readable.readabilityHandler = nil
                collector.finish()
            } else {
                collector.append(chunk)
            }
        }
        do {
            try process.run()
        } catch {
            handle.readabilityHandler = nil
            throw error
        }
        // Drop our copy of the write end. A process spawned while we still held it would
        // inherit the descriptor and keep the pipe open after this child exits.
        try? output.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        var timedOut = false
        if process.isRunning {
            timedOut = true
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(1)
            while process.isRunning && Date() < graceDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        // Bound the exit wait too: a process that ignores SIGKILL must not hold the caller
        // forever, and its status is unreadable while it is still running.
        let exitDeadline = Date().addingTimeInterval(2)
        while process.isRunning && Date() < exitDeadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        let data = collector.waitForFinish(2)
        handle.readabilityHandler = nil
        if timedOut || process.isRunning {
            throw NonZeroExit()
        }
        if throwOnFailure, process.terminationStatus != 0 {
            throw NonZeroExit()
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
