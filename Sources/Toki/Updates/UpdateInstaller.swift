import AppKit
import CryptoKit
import Foundation
import Security

struct PreparedUpdate {
    let stagedAppURL: URL
    let targetAppURL: URL
    let version: String
}

struct HelperRequest: Equatable {
    let stagedAppURL: URL
    let targetAppURL: URL
    let expectedVersion: String
    let parentPID: Int32
}

enum HelperInvocation: Equatable {
    case notHelper
    case invalid(String)
    case install(HelperRequest)
}

// Reference box so the concurrent stderr read can hand its result back across the
// DispatchGroup barrier without capturing a mutable local (which the compiler flags).
private struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    var data: Data {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}

/// Rejects a redirect before URLSession follows it, so the download can only move between
/// GitHub-controlled hosts. Returning nil cancels the redirect and leaves the 3xx response,
/// which `prepare` then rejects because it is not a success status.
private final class TrustedRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, UpdateInstaller.isTrustedAssetURL(url) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum UpdateInstaller {
    /// Hosts GitHub uses for the initial release URL and the asset CDN it redirects to.
    /// Redirects are checked hop by hop so a compromised or misconfigured release cannot
    /// hand the updater an arbitrary host.
    private static let trustedAssetHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
    ]

    static func prepare(
        downloadURL: URL,
        expectedVersion: String,
        expectedDigest: String? = nil
    ) async throws -> PreparedUpdate {
        guard isTrustedDownloadURL(downloadURL) else {
            throw LocalizedErrorMessage("The release download is not a trusted GitHub DMG.")
        }
        let expectedSHA256: String?
        if let expectedDigest {
            guard let normalized = normalizedSHA256Digest(expectedDigest) else {
                throw LocalizedErrorMessage("The release download has an invalid checksum.")
            }
            expectedSHA256 = normalized
        } else {
            expectedSHA256 = nil
        }
        // A Developer ID build is authenticated by its designated requirement. An ad-hoc
        // build has no publisher identity, so the release digest is the only bound it has.
        if expectedSHA256 == nil, teamIdentifier(of: Bundle.main.bundleURL) == nil {
            throw LocalizedErrorMessage("The release download has no checksum, so an ad-hoc build cannot verify it.")
        }

        var request = URLRequest(url: downloadURL)
        request.setValue(appUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 60
        let redirectGuard = TrustedRedirectDelegate()
        let (temporaryDownload, response) = try await URLSession.shared.download(
            for: request,
            delegate: redirectGuard
        )
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let finalURL = http.url,
              isTrustedAssetURL(finalURL) else {
            throw LocalizedErrorMessage("GitHub could not download the update.")
        }
        if let expectedSHA256 {
            let actual = try sha256Hex(of: temporaryDownload)
            guard actual == expectedSHA256 else {
                throw LocalizedErrorMessage("The downloaded update did not match the release checksum.")
            }
        }

        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokiUpdate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        let dmgURL = workingDirectory.appendingPathComponent("update.dmg")
        try FileManager.default.moveItem(at: temporaryDownload, to: dmgURL)

        var mountURL: URL?
        do {
            mountURL = try mount(dmgURL)
            guard let mountedURL = mountURL,
                  let sourceApp = try FileManager.default.contentsOfDirectory(
                    at: mountedURL,
                    includingPropertiesForKeys: nil
                  ).first(where: { $0.lastPathComponent == "Toki.app" }) else {
                throw LocalizedErrorMessage("The update DMG does not contain Toki.app.")
            }

            try verify(app: sourceApp, expectedVersion: expectedVersion)
            let stagedApp = workingDirectory.appendingPathComponent("Toki.app", isDirectory: true)
            try FileManager.default.copyItem(at: sourceApp, to: stagedApp)

            try unmount(mountedURL)
            mountURL = nil
            try? FileManager.default.removeItem(at: dmgURL)

            return PreparedUpdate(
                stagedAppURL: stagedApp,
                targetAppURL: installedAppURL(),
                version: expectedVersion
            )
        } catch {
            if let mountURL { try? unmount(mountURL) }
            try? FileManager.default.removeItem(at: workingDirectory)
            throw error
        }
    }

    @discardableResult
    static func launchHelper(for update: PreparedUpdate) throws -> Int32 {
        guard let executable = Bundle.main.executableURL else {
            throw LocalizedErrorMessage("Toki could not locate its update helper.")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--install-update",
            update.stagedAppURL.path,
            update.targetAppURL.path,
            update.version,
            String(ProcessInfo.processInfo.processIdentifier)
        ]
        try process.run()
        return process.processIdentifier
    }

    /// Classifies the command line before any filesystem work. A malformed helper invocation
    /// is reported as such rather than falling through to a normal app launch, so a caller
    /// cannot use a bad argument list to leave the app running in an unexpected state.
    static func helperInvocation(arguments: [String]) -> HelperInvocation {
        guard arguments.count >= 2, arguments[1] == "--install-update" else {
            return .notHelper
        }
        guard arguments.count == 6 else {
            return .invalid("The update helper was invoked with the wrong number of arguments.")
        }
        guard let parentPID = Int32(arguments[5]), parentPID > 0 else {
            return .invalid("The update helper received an invalid parent process id.")
        }
        // Resolve exactly once. Validating one resolution and storing another leaves a window
        // where a symlink swap changes which bundle the helper later moves.
        let stagedApp = URL(fileURLWithPath: arguments[2]).resolvingSymlinksInPath()
        let targetApp = URL(fileURLWithPath: arguments[3]).resolvingSymlinksInPath()
        let runningBundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let temporaryDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let expectedVersion = arguments[4]
        if let error = validateHelperRequest(
            stagedApp: stagedApp,
            targetApp: targetApp,
            parentPID: parentPID,
            expectedVersion: expectedVersion,
            temporaryDirectory: temporaryDirectory,
            runningBundle: runningBundle,
            resolve: false
        ) {
            return .invalid(error)
        }
        return .install(HelperRequest(
            stagedAppURL: stagedApp,
            // The target is the bundle this helper is running from, not whatever path the
            // caller named. Validation above already proved the two are the same.
            targetAppURL: runningBundle,
            expectedVersion: expectedVersion,
            parentPID: parentPID
        ))
    }

    /// The helper runs as the same user as the app it replaces, so path checks are about
    /// keeping a stray local invocation from turning into an arbitrary file swap, not about
    /// defending against a different account. The staged bundle must be the one `prepare`
    /// created under the temporary directory, and the target must be the bundle this helper
    /// is running from.
    static func validateHelperRequest(
        stagedApp: URL,
        targetApp: URL,
        parentPID: Int32,
        expectedVersion: String,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        runningBundle: URL = Bundle.main.bundleURL,
        resolve: Bool = true
    ) -> String? {
        guard parentPID > 0 else {
            return "The update helper received an invalid parent process id."
        }
        guard !expectedVersion.isEmpty else {
            return "The update helper received an empty version."
        }
        // Resolve symlinks before comparing. A staging entry that points outside the temp
        // directory would otherwise pass the textual prefix check and then be moved into place.
        // Callers that already resolved pass resolve: false so validation and use see the
        // same path.
        let staged = resolve ? stagedApp.resolvingSymlinksInPath() : stagedApp
        let target = resolve ? targetApp.resolvingSymlinksInPath() : targetApp
        let temp = resolve ? temporaryDirectory.resolvingSymlinksInPath() : temporaryDirectory
        let running = resolve ? runningBundle.resolvingSymlinksInPath() : runningBundle
        guard staged.lastPathComponent == "Toki.app", staged.pathExtension == "app" else {
            return "The staged update is not a Toki app bundle."
        }
        guard target.pathExtension == "app" else {
            return "The update target is not an app bundle."
        }
        guard staged != target else {
            return "The staged update and the target are the same bundle."
        }
        let stagingRoot = staged.deletingLastPathComponent()
        guard stagingRoot.lastPathComponent.hasPrefix("TokiUpdate-") else {
            return "The staged update is not in a Toki update directory."
        }
        guard stagingRoot.deletingLastPathComponent() == temp else {
            return "The staged update is outside the temporary directory."
        }
        guard target == running else {
            return "The update target is not the running app bundle."
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: staged.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return "The staged update is missing."
        }
        return nil
    }

    private static func identity(of url: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// Waits for the app that launched the helper to exit. A positive PID is required, and
    /// the wait is bounded so a stuck or reused PID cannot leave the helper running forever.
    static func waitForParentExit(pid: Int32, timeout: TimeInterval) -> Bool {
        guard pid > 0 else { return false }
        let deadline = Date().addingTimeInterval(timeout)
        while kill(pid, 0) == 0 {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return true
    }

    static func runHelper(_ request: HelperRequest) -> Bool {
        func fail(_ message: String) -> Bool {
            if let opsURL = try? RuntimeDirectory.resolve().operationsURL {
                UpdateOperationStore.markFailedForHandoff(
                    parentPID: request.parentPID,
                    targetVersion: request.expectedVersion,
                    message: message,
                    at: opsURL
                )
            }
            fputs("Toki update failed: \(message)\n", stderr)
            return false
        }

        guard waitForParentExit(pid: request.parentPID, timeout: 60) else {
            return fail("the previous app did not exit.")
        }
        // The staging path was resolved when the helper started. If it now resolves somewhere
        // else, a symlink was swapped in while the parent was exiting; refuse the swap.
        let stagedApp = request.stagedAppURL.resolvingSymlinksInPath()
        guard stagedApp == request.stagedAppURL, !isSymlink(stagedApp) else {
            return fail("the staged update moved during installation.")
        }
        let targetApp = request.targetAppURL
        let targetParent = targetApp.deletingLastPathComponent()
        guard let stagedIdentity = identity(of: stagedApp),
              let targetParentIdentity = identity(of: targetParent) else {
            return fail("the staged update or its destination disappeared.")
        }
        do {
            // Re-verify the copied bundle immediately before the swap. `prepare` verified the
            // mounted copy; this catches a staged bundle that changed on disk in between.
            try verify(app: stagedApp, expectedVersion: request.expectedVersion)
        } catch {
            DiagnosticLogger.shared.record(.error, component: "updater_helper", code: "staged_verify_failed", detail: diagnosticErrorDetail(error))
            DiagnosticLogger.shared.flush()
            return fail(error.localizedDescription)
        }
        // Pin the objects that were verified. A path swap between verification and the move
        // would otherwise let a different bundle take the verified bundle's place.
        guard identity(of: stagedApp) == stagedIdentity,
              identity(of: targetParent) == targetParentIdentity,
              !isSymlink(stagedApp) else {
            return fail("the staged update changed during verification.")
        }

        let fileManager = FileManager.default
        let backup = targetParent.appendingPathComponent("Toki.previous.app", isDirectory: true)
        do {
            try fileManager.createDirectory(at: targetParent, withIntermediateDirectories: true)
            try? fileManager.removeItem(at: backup)
            if fileManager.fileExists(atPath: targetApp.path) {
                try fileManager.moveItem(at: targetApp, to: backup)
            }
            guard identity(of: stagedApp) == stagedIdentity,
                  identity(of: targetParent) == targetParentIdentity,
                  !isSymlink(stagedApp) else {
                if fileManager.fileExists(atPath: backup.path) {
                    try? fileManager.moveItem(at: backup, to: targetApp)
                }
                return fail("the staged update changed before the swap.")
            }
            do {
                try fileManager.moveItem(at: stagedApp, to: targetApp)
            } catch {
                if fileManager.fileExists(atPath: backup.path) {
                    try? fileManager.moveItem(at: backup, to: targetApp)
                }
                throw error
            }
            try? fileManager.removeItem(at: backup)
            try? fileManager.removeItem(at: stagedApp.deletingLastPathComponent())

            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = [targetApp.path]
            try open.run()
        } catch {
            DiagnosticLogger.shared.record(.error, component: "updater_helper", code: "replace_failed", detail: diagnosticErrorDetail(error))
            DiagnosticLogger.shared.flush()
            return fail(error.localizedDescription)
        }
        return true
    }

    static func isTrustedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme == "https",
              url.host?.lowercased() == "github.com",
              url.pathExtension.lowercased() == "dmg",
              !url.path.contains("..") else {
            return false
        }
        return url.path.hasPrefix("/aashutoshrathi/toki/releases/download/")
    }

    static func isTrustedAssetURL(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return trustedAssetHosts.contains(host)
    }

    /// GitHub reports asset digests as `sha256:<hex>`. Accept a bare 64-character hex digest
    /// too, but reject anything else rather than silently skipping verification.
    static func normalizedSHA256Digest(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hex: String
        if trimmed.hasPrefix("sha256:") {
            hex = String(trimmed.dropFirst("sha256:".count))
        } else if trimmed.count == 64 {
            hex = trimmed
        } else {
            return nil
        }
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return hex
    }

    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: 1 << 20) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func installedAppURL() -> URL {
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            return bundleURL
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Toki.app", isDirectory: true)
    }

    static func bundleVersion(at appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let info = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any] else {
            return nil
        }
        if let release = info["TokiReleaseVersion"] as? String, !release.isEmpty {
            return release
        }
        if let marketing = info["CFBundleShortVersionString"] as? String, !marketing.isEmpty {
            return marketing
        }
        return nil
    }

    private static func verify(app: URL, expectedVersion: String) throws {
        // Read Info.plist directly off disk rather than through `Bundle(url:)`, which caches
        // per path and can return stale metadata if a retry mounts another image at the same
        // `/Volumes/Toki X.Y.Z` mount point.
        let plistURL = app.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let info = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any],
              releaseMetadataMatches(
                bundleID: info["CFBundleIdentifier"] as? String,
                marketingVersion: info["CFBundleShortVersionString"] as? String,
                releaseVersionStamp: info["TokiReleaseVersion"] as? String,
                expectedVersion: expectedVersion
              ) else {
            throw LocalizedErrorMessage("The downloaded app identity or version does not match the release.")
        }

        let mainExecutable = app.appendingPathComponent("Contents/MacOS/Toki")
        let widgetExecutable = app.appendingPathComponent("Contents/PlugIns/TokiWidgets.appex/Contents/MacOS/TokiWidgets")
        for executable in [mainExecutable, widgetExecutable] {
            guard supportsHostArchitecture(executable: executable) else {
                throw LocalizedErrorMessage("The downloaded app is not compatible with this Mac's architecture.")
            }
        }

        _ = try run("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", app.path])

        // Enforce the running app's full designated requirement, not just a Team ID string.
        // That binds the candidate to the same signing identity and certificate chain. An
        // ad-hoc build's requirement includes its own CDHash, so applying it to the next
        // release would reject every valid update; the digest is its bound instead.
        if teamIdentifier(of: Bundle.main.bundleURL) != nil {
            guard let requirement = designatedRequirement(of: Bundle.main.bundleURL) else {
                throw LocalizedErrorMessage("Toki could not read this copy’s signing requirement.")
            }
            var candidate: SecStaticCode?
            guard SecStaticCodeCreateWithPath(app as CFURL, [], &candidate) == errSecSuccess,
                  let candidate,
                  SecStaticCodeCheckValidity(candidate, [], requirement) == errSecSuccess else {
                throw LocalizedErrorMessage("The downloaded app does not satisfy this copy of Toki's signing requirement.")
            }
        }
    }

    static func designatedRequirement(of app: URL) -> SecRequirement? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess,
              let code else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    static func teamIdentifier(of app: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &information
        ) == errSecSuccess,
              let dict = information as? [String: Any],
              let team = dict["teamid"] as? String,
              !team.isEmpty else {
            return nil
        }
        return team
    }

    static func releaseMetadataMatches(
        bundleID: String?,
        marketingVersion: String?,
        releaseVersionStamp: String?,
        expectedVersion: String
    ) -> Bool {
        guard bundleID == "local.toki",
              let marketingVersion,
              versionMatchesRelease(bundleVersion: marketingVersion, releaseVersion: expectedVersion) else {
            return false
        }
        if let releaseVersionStamp, !releaseVersionStamp.isEmpty {
            return releaseVersionStamp == expectedVersion
        }
        return true
    }

    static func supportsHostArchitecture(
        executable: URL,
        preferredArch: HostArchitecture = UpdateChecker.preferredArchitecture
    ) -> Bool {
        // /usr/bin/lipo is a developer-tool shim and fails without Xcode or Command Line Tools.
        // Inspect the executable directly with the system API, which also avoids bundle caching.
        guard let architectures = CFBundleCopyExecutableArchitecturesForURL(executable as CFURL) as? [NSNumber] else {
            return false
        }
        let expected = preferredArch == .arm64
            ? kCFBundleExecutableArchitectureARM64
            : kCFBundleExecutableArchitectureX86_64
        return architectures.contains { $0.intValue == Int(expected) }
    }

    // A prerelease tag (`2.5.0-beta.1`) carries a suffix the app's `CFBundleShortVersionString`
    // (`2.5.0`) never does, so compare against the base version. Stable tags match exactly.
    static func versionMatchesRelease(bundleVersion: String, releaseVersion: String) -> Bool {
        let base = releaseVersion.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? releaseVersion
        return bundleVersion == base
    }

    private static func mount(_ dmgURL: URL) throws -> URL {
        let data = try run("/usr/bin/hdiutil", arguments: ["attach", "-nobrowse", "-readonly", "-plist", dmgURL.path])
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first else {
            throw LocalizedErrorMessage("Toki could not mount the update DMG.")
        }
        return URL(fileURLWithPath: mountPoint, isDirectory: true)
    }

    private static func unmount(_ mountURL: URL) throws {
        _ = try run("/usr/bin/hdiutil", arguments: ["detach", mountURL.path])
    }

    private static func run(
        _ executable: String,
        arguments: [String],
        timeout: TimeInterval = 60
    ) throws -> Data {
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        // Keep stdout and stderr separate (stdout is parsed as a plist for hdiutil), but
        // drain them concurrently so neither pipe can fill and deadlock the child.
        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
        }
        DispatchQueue.global().async(group: group) {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        var timedOut = false
        if process.isRunning {
            timedOut = true
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(5)
            while process.isRunning && Date() < graceDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        // A descendant can inherit the pipe and keep it open after the child exits. Do not
        // let that turn a bounded command into an unbounded wait.
        _ = group.wait(timeout: .now() + 2)
        let data = outBox.data
        let errData = errBox.data
        let exitDeadline = Date().addingTimeInterval(2)
        while process.isRunning && Date() < exitDeadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if timedOut || process.isRunning {
            throw LocalizedErrorMessage("\(executable) did not finish in time.")
        }
        guard process.terminationStatus == 0 else {
            let detail = String(data: data, encoding: .utf8) ?? ""
            let errDetail = String(data: errData, encoding: .utf8) ?? ""
            let message = [detail, errDetail]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw LocalizedErrorMessage(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }
}
