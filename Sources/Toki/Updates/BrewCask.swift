import Foundation

/// Routes in-app updates through Homebrew when a cask installed this copy of Toki.
///
/// The updater's DMG swap replaces the bundle in place, which desyncs brew's receipt from
/// the app on disk; a later `brew upgrade` then clobbers the newer build.
struct BrewCaskInstall: Equatable, Sendable {
    let cask: String
    let brewPrefix: String

    var brewBinary: String { brewPrefix + "/bin/brew" }
}

/// A finished `brew` invocation. `status` is nil when brew could not be launched at all;
/// `timedOut` is set when the deadline expired and the process was terminated.
struct BrewCaskResult: Equatable, Sendable {
    let status: Int32?
    let output: String
    var timedOut: Bool = false

    var succeeded: Bool { status == 0 && !timedOut }
}

/// Collects pipe output on the readability queue so a descendant that inherits the write end
/// cannot keep the caller blocked in `readDataToEndOfFile` after brew itself has exited.
private final class BrewOutputCollector: @unchecked Sendable {
    private let condition = NSCondition()
    private var buffer = Data()
    private var finished = false

    func append(_ data: Data) {
        condition.lock()
        buffer.append(data)
        condition.broadcast()
        condition.unlock()
    }

    func finish() {
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    func waitForFinish(timeout: TimeInterval) -> Data {
        condition.lock()
        let deadline = Date().addingTimeInterval(timeout)
        while !finished {
            if !condition.wait(until: deadline) { break }
        }
        let data = buffer
        condition.unlock()
        return data
    }
}

enum BrewCask {
    static let stableCask = "toki"
    static let betaCask = "toki-beta"
    static let tap = "aashutoshrathi/tap"

    static func qualified(_ cask: String) -> String { "\(tap)/\(cask)" }

    /// The cask whose Caskroom entry resolves to the running bundle, and the prefix owning
    /// it. The `app` stanza moves the bundle out of the Caskroom and leaves a symlink
    /// pointing at it, so only the cask side can see the relationship - which also keeps
    /// detection independent of `--appdir`. Intel Homebrew lives under /usr/local, so more
    /// than one base has to be probed.
    static func installedCask(
        bundleURL: URL,
        caskroomBases: [URL],
        caskNames: [String] = [stableCask, betaCask]
    ) -> BrewCaskInstall? {
        let resolvedBundle = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        for base in caskroomBases {
            guard let cask = caskNames.first(where: { name in
                appPaths(in: base.appendingPathComponent(name)).contains(resolvedBundle)
            }) else { continue }
            return BrewCaskInstall(cask: cask, brewPrefix: base.deletingLastPathComponent().path)
        }
        return nil
    }

    private static func appPaths(in caskDir: URL) -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: caskDir,
            includingPropertiesForKeys: nil
        )) ?? []
        return entries.map {
            $0.appendingPathComponent("Toki.app").resolvingSymlinksInPath().standardizedFileURL.path
        }
    }

    static func cask(for channel: UpdateChannel) -> String {
        channel == .beta ? betaCask : stableCask
    }

    static func channel(for cask: String) -> UpdateChannel {
        cask == betaCask ? .beta : .stable
    }

    /// Only the beta cask carries prereleases, so the stable cask can never deliver one.
    static func canDeliver(cask: String, isPrerelease: Bool) -> Bool {
        !isPrerelease || cask == betaCask
    }

    /// Homebrew resolves a bare cask token against its own checkout of the tap, and only
    /// refreshes a third-party tap on its own schedule: every 24 hours for a bare token,
    /// every 5 minutes when the argument names the tap (`brew`'s auto-update looks for an
    /// `owner/tap/cask` shaped argument). For the first day after a release that is the
    /// difference between an upgrade and `Not upgrading toki, the latest version is
    /// already installed` - which brew reports as a warning and an exit status of 0, so
    /// the handoff reads as a success that changed nothing.
    ///
    /// Only the steps that have to resolve a version are named this way. An uninstall acts
    /// on what is already recorded in the Caskroom, and would fail with the tap gone.
    static func upgradeCommand(for cask: String) -> [String] {
        ["upgrade", "--cask", qualified(cask)]
    }

    /// Refreshing every tap is heavier than the upgrade itself, so it is a fallback for
    /// when brew's snapshot is old enough that the upgrade found nothing to do, not a
    /// preamble to every update.
    static let refreshCommand: [String] = ["update", "--quiet"]

    /// What to tell someone the upgrade could not help. `update` refreshes the tap;
    /// `reinstall` ignores a receipt claiming the new version is already installed, which
    /// is the state left behind when the app on disk stopped matching brew's records.
    /// Repeating `brew upgrade` is the one thing that cannot work: it just no-ops again.
    static func recoveryAdvice(for cask: String) -> String {
        "Run `brew update && brew reinstall --cask \(qualified(cask))`."
    }

    /// `conflicts_with` makes brew refuse to install either cask while the other is
    /// present, so a switch is uninstall-then-install. Fetching first matters because the
    /// uninstall deletes the bundle this process runs from: a download that fails after
    /// that point would leave no app on disk.
    ///
    /// The refresh is what keeps that prefetch honest. `fetch` is not one of the commands
    /// brew auto-updates a tap for, but `install` is, so a stale snapshot would have the
    /// fetch cache one version and the install then refresh, resolve a newer one, and
    /// download it for the first time with the old app already deleted. Refreshing before
    /// the fetch means both steps resolve against the same revision of the tap, and it
    /// fails, if it fails at all, while the installed app is still there.
    ///
    /// `brew update` also fails when any unrelated tap is broken (a deleted GitHub repo is
    /// enough), so its failure cannot block a switch. The later steps run with auto-update
    /// off instead, which keeps fetch and install on the same revision either way.
    static func switchCommands(from installed: String, to target: String) -> [[String]] {
        [
            refreshCommand,
            ["fetch", "--cask", qualified(target)],
            ["uninstall", "--cask", installed],
            ["install", "--cask", qualified(target)],
        ]
    }

    /// Installing resolves a version too, so it is named the same way as the upgrade.
    static func installCommand(for cask: String) -> [String] {
        ["install", "--cask", qualified(cask)]
    }

    /// `reinstall` ignores a receipt that already claims the cask is installed. An interrupted
    /// uninstall can leave that receipt behind after removing the app, and a plain `install`
    /// would then skip restoring the missing bundle.
    static func reinstallCommand(for cask: String) -> [String] {
        ["reinstall", "--cask", qualified(cask)]
    }

    /// Recovery has to put the bundle back where it came from. Without `--appdir`, Homebrew
    /// falls back to `/Applications` and a custom install directory stays empty.
    static func recoveryCommand(for cask: String, appDir: String, reinstall: Bool) -> [String] {
        [
            reinstall ? "reinstall" : "install",
            "--cask",
            qualified(cask),
            "--appdir=\(appDir)",
        ]
    }

    /// Homebrew records cask trust per cask, not per tap, so installing `toki` never trusts
    /// `toki-beta` and every switch command against the target is refused until this runs.
    static func trustCommand(for cask: String) -> [String] {
        ["trust", "--cask", qualified(cask)]
    }

    static func isUninstall(_ command: [String]) -> Bool {
        command.first == "uninstall"
    }

    /// Runs off the main actor because brew takes minutes.
    static let pinnedTapEnvironment = ["HOMEBREW_NO_AUTO_UPDATE": "1"]

    /// A brew step that has not finished in this long is treated as hung. The value is
    /// deliberately generous: a cold `brew upgrade --cask` can download a full DMG.
    static let defaultTimeout: TimeInterval = 900
    static let terminationGracePeriod: TimeInterval = 5

    static func run(
        _ arguments: [String],
        brewBinary: String,
        environment: [String: String] = [:],
        timeout: TimeInterval = defaultTimeout,
        gracePeriod: TimeInterval = terminationGracePeriod
    ) async -> BrewCaskResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: brewBinary)
                process.arguments = arguments
                if !environment.isEmpty {
                    process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
                }
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                let collector = BrewOutputCollector()
                let handle = pipe.fileHandleForReading
                handle.readabilityHandler = { readable in
                    let data = readable.availableData
                    if data.isEmpty {
                        readable.readabilityHandler = nil
                        collector.finish()
                    } else {
                        collector.append(data)
                    }
                }
                do {
                    try process.run()
                    // Put brew and its descendants in their own process group so a timeout
                    // can stop the whole tree, not just the Ruby process. The parent may
                    // race the child's exec; a failure here falls back to the PID below.
                    _ = setpgid(process.processIdentifier, process.processIdentifier)
                    let deadline = Date().addingTimeInterval(timeout)
                    while process.isRunning && Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    var timedOut = false
                    if process.isRunning {
                        timedOut = true
                        let group = process.processIdentifier
                        kill(-group, SIGTERM)
                        process.terminate()
                        let graceDeadline = Date().addingTimeInterval(gracePeriod)
                        while process.isRunning && Date() < graceDeadline {
                            Thread.sleep(forTimeInterval: 0.05)
                        }
                        // Escalate against the group even when the leader exited: a TERM-
                        // resistant descendant can outlive it and keep the pipe open.
                        kill(-group, SIGKILL)
                        if process.isRunning {
                            kill(process.processIdentifier, SIGKILL)
                        }
                    }
                    // Bound the exit wait too: a process that ignores SIGKILL (or a zombie
                    // parent) must not hold the continuation forever.
                    let exitDeadline = Date().addingTimeInterval(2)
                    while process.isRunning && Date() < exitDeadline {
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    // A descendant can inherit the pipe and keep it open after brew exits.
                    // Drain what is already buffered, then stop waiting for EOF.
                    var output = String(data: collector.waitForFinish(timeout: 2), encoding: .utf8) ?? ""
                    handle.readabilityHandler = nil
                    if timedOut {
                        if !output.isEmpty { output += "\n" }
                        output += "brew timed out after \(Int(timeout.rounded()))s"
                    }
                    continuation.resume(returning: BrewCaskResult(
                        status: timedOut ? 124 : (process.isRunning ? nil : process.terminationStatus),
                        output: output,
                        timedOut: timedOut
                    ))
                } catch {
                    handle.readabilityHandler = nil
                    continuation.resume(returning: BrewCaskResult(status: nil, output: error.localizedDescription))
                }
            }
        }
    }

    static func failureReason(_ output: String) -> String? {
        let lines = output
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let reason = lines.last(where: { $0.hasPrefix("Error:") }) ?? lines.last else { return nil }
        return String(reason.prefix(200))
    }

    /// Parsed off disk rather than through `Bundle(url:)`, which hands back the running
    /// app's already-loaded bundle and the Info dictionary it cached before brew swapped
    /// the file - a stale read that fails every successful upgrade.
    static func handoffSucceeded(appURL: URL, expectedVersion: String) -> Bool {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return false }
        return handoffSucceeded(
            bundleVersion: info["TokiReleaseVersion"] as? String,
            marketingVersion: info["CFBundleShortVersionString"] as? String,
            expectedVersion: expectedVersion
        )
    }

    /// `TokiReleaseVersion` distinguishes beta iterations that share one marketing version
    /// (`-beta.1` and `-beta.2` both report `2.5.0`); without the stamp a beta is
    /// indistinguishable from its siblings, so only an exact stable match can pass.
    static func handoffSucceeded(bundleVersion: String?, marketingVersion: String?, expectedVersion: String) -> Bool {
        if let bundleVersion, !bundleVersion.isEmpty {
            return bundleVersion == expectedVersion
        }
        guard let marketingVersion, !expectedVersion.contains("-") else { return false }
        return marketingVersion == expectedVersion
    }
}
