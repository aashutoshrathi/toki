import Darwin
import Foundation

struct CLILinkInspection: Sendable, Equatable {
    let linkPath: String
    let exists: Bool
    let isSymlink: Bool
    let targetPath: String?
    let targetExists: Bool
    let pointsToCurrentExecutable: Bool
    let pointsToTokiBundle: Bool
    let brewOwned: Bool
}

struct CLIDoctorReport: Sendable, Equatable {
    let currentExecutable: String
    let brewCask: String?
    let resolvedOnPATH: String?
    let shadowedPaths: [String]
    let candidates: [CLILinkInspection]
    let pathIncludesLocalBin: Bool
}

enum CLILinkManager {
    static var defaultBinDir: String {
        expandedPath("~/.local/bin")
    }

    static let defaultCaskroomBases: [URL] = [
        URL(fileURLWithPath: "/opt/homebrew/Caskroom", isDirectory: true),
        URL(fileURLWithPath: "/usr/local/Caskroom", isDirectory: true)
    ]

    static func inspect(
        linkPath: String,
        currentExecutable: String,
        caskroomBases: [URL] = defaultCaskroomBases
    ) -> CLILinkInspection {
        var info = stat()
        guard lstat(linkPath, &info) == 0 else {
            return CLILinkInspection(
                linkPath: linkPath,
                exists: false,
                isSymlink: false,
                targetPath: nil,
                targetExists: false,
                pointsToCurrentExecutable: false,
                pointsToTokiBundle: false,
                brewOwned: false
            )
        }
        let isSymlink = (info.st_mode & S_IFMT) == S_IFLNK
        let target = isSymlink ? (try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath)) : nil
        let resolvedTarget: String? = target.map { raw in
            if raw.hasPrefix("/") { return raw }
            return URL(fileURLWithPath: linkPath).deletingLastPathComponent().appendingPathComponent(raw).standardized.path
        }
        let targetExists = resolvedTarget.map { FileManager.default.fileExists(atPath: $0) } ?? FileManager.default.fileExists(atPath: linkPath)
        let normalizedCurrent = URL(fileURLWithPath: currentExecutable).resolvingSymlinksInPath().path
        let normalizedTarget = resolvedTarget.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let pointsToCurrent = normalizedTarget == normalizedCurrent
        let pointsToToki = (resolvedTarget ?? "").contains("Toki.app/Contents/MacOS/Toki")
            || (resolvedTarget ?? "").contains("/Caskroom/toki")
            || pointsToCurrent
        let brewOwned = isHomebrewOwnedLink(
            linkPath: linkPath,
            resolvedTarget: resolvedTarget,
            pointsToToki: pointsToToki,
            caskroomBases: caskroomBases
        )

        return CLILinkInspection(
            linkPath: linkPath,
            exists: true,
            isSymlink: isSymlink,
            targetPath: resolvedTarget,
            targetExists: targetExists,
            pointsToCurrentExecutable: pointsToCurrent,
            pointsToTokiBundle: pointsToToki,
            brewOwned: brewOwned
        )
    }

    private static func canonicalLinkPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let resolvedParent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return resolvedParent.appendingPathComponent(url.lastPathComponent).path
    }

    private static func isHomebrewOwnedLink(
        linkPath: String,
        resolvedTarget: String?,
        pointsToToki: Bool,
        caskroomBases: [URL]
    ) -> Bool {
        guard pointsToToki else { return false }
        if (resolvedTarget ?? "").contains("/Caskroom/toki") {
            return true
        }
        let canonicalLink = canonicalLinkPath(linkPath)
        let appleSiliconBinLink = canonicalLinkPath("/opt/homebrew/bin/toki")
        if canonicalLink == appleSiliconBinLink,
           caskroomBases.contains(where: { $0.standardizedFileURL.path == "/opt/homebrew/Caskroom" }) {
            return true
        }
        if let bundleURL = appBundleURL(fromExecutablePath: resolvedTarget),
           let install = BrewCask.installedCask(bundleURL: bundleURL, caskroomBases: caskroomBases) {
            let brewBinLink = canonicalLinkPath(
                URL(fileURLWithPath: install.brewPrefix, isDirectory: true)
                    .appendingPathComponent("bin/toki")
                    .path
            )
            if canonicalLink == brewBinLink {
                return true
            }
        }
        return false
    }

    private static func appBundleURL(fromExecutablePath path: String?) -> URL? {
        guard let path else { return nil }
        let marker = ".app/Contents/MacOS/"
        guard let range = path.range(of: marker) else { return nil }
        let appPath = String(path[..<range.lowerBound]) + ".app"
        return URL(fileURLWithPath: appPath, isDirectory: true)
    }

    static func install(
        binDir: String? = nil,
        executablePath: String = Bundle.main.executableURL?.path ?? ProcessInfo.processInfo.arguments[0],
        caskroomBases: [URL] = defaultCaskroomBases,
        dryRun: Bool = false
    ) throws -> (linkPath: String, targetPath: String, status: String, pathHint: String?) {
        let dirPath = expandedPath(binDir ?? defaultBinDir)
        let linkPath = URL(fileURLWithPath: dirPath, isDirectory: true).appendingPathComponent("toki").path
        let targetPath = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().path
        let existing = inspect(linkPath: linkPath, currentExecutable: targetPath, caskroomBases: caskroomBases)

        if existing.exists {
            if existing.pointsToCurrentExecutable {
                return (linkPath, targetPath, "already_installed", pathHintIfMissing(dirPath: dirPath))
            }
            if existing.brewOwned {
                throw LocalizedErrorMessage("`\(linkPath)` is managed by Homebrew. Use `brew upgrade --cask toki` instead.")
            }
            guard existing.isSymlink, existing.pointsToTokiBundle || !existing.targetExists else {
                throw LocalizedErrorMessage("Refusing to overwrite unrelated file at `\(linkPath)`. Choose another `--bin-dir` or remove it manually.")
            }
        }

        if dryRun {
            return (linkPath, targetPath, existing.exists ? "would_replace" : "would_install", pathHintIfMissing(dirPath: dirPath))
        }

        try FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: true)
        let tempPath = URL(fileURLWithPath: dirPath, isDirectory: true)
            .appendingPathComponent(".toki-link-\(UUID().uuidString)")
            .path
        try FileManager.default.createSymbolicLink(atPath: tempPath, withDestinationPath: targetPath)
        if rename(tempPath, linkPath) != 0 {
            let err = errno
            _ = unlink(tempPath)
            throw LocalizedErrorMessage("Failed to install symlink at `\(linkPath)`: \(String(cString: strerror(err)))")
        }

        let verified = inspect(linkPath: linkPath, currentExecutable: targetPath, caskroomBases: caskroomBases)
        guard verified.pointsToCurrentExecutable else {
            throw LocalizedErrorMessage("Symlink verification failed at `\(linkPath)`.")
        }
        return (linkPath, targetPath, existing.exists ? "replaced" : "installed", pathHintIfMissing(dirPath: dirPath))
    }

    static func uninstall(
        binDir: String? = nil,
        executablePath: String = Bundle.main.executableURL?.path ?? ProcessInfo.processInfo.arguments[0],
        caskroomBases: [URL] = defaultCaskroomBases,
        dryRun: Bool = false
    ) throws -> (linkPath: String, status: String) {
        let dirPath = expandedPath(binDir ?? defaultBinDir)
        let linkPath = URL(fileURLWithPath: dirPath, isDirectory: true).appendingPathComponent("toki").path
        let existing = inspect(linkPath: linkPath, currentExecutable: executablePath, caskroomBases: caskroomBases)
        guard existing.exists else {
            return (linkPath, "not_present")
        }
        if existing.brewOwned {
            throw LocalizedErrorMessage("`\(linkPath)` is managed by Homebrew; uninstall via Homebrew instead.")
        }
        guard existing.isSymlink, existing.pointsToTokiBundle || !existing.targetExists else {
            throw LocalizedErrorMessage("Refusing to remove non-Toki file at `\(linkPath)`.")
        }
        if dryRun {
            return (linkPath, "would_remove")
        }
        guard unlink(linkPath) == 0 else {
            throw LocalizedErrorMessage("Failed to remove `\(linkPath)`: \(String(cString: strerror(errno)))")
        }
        return (linkPath, "removed")
    }

    static func doctor(
        executablePath: String = Bundle.main.executableURL?.path ?? ProcessInfo.processInfo.arguments[0],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> CLIDoctorReport {
        let currentExec = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().path
        let pathEnv = environment["PATH"] ?? ""
        let pathEntries = pathEnv.split(separator: ":").map(String.init)
        var foundOnPATH: [String] = []
        for entry in pathEntries {
            let candidate = URL(fileURLWithPath: expandedPath(entry), isDirectory: true).appendingPathComponent("toki").path
            var info = stat()
            if lstat(candidate, &info) == 0, !foundOnPATH.contains(candidate) {
                foundOnPATH.append(candidate)
            }
        }
        let standardDirs = [defaultBinDir, "/opt/homebrew/bin", "/usr/local/bin"]
        var inspectPaths = foundOnPATH
        for dir in standardDirs {
            let p = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("toki").path
            if !inspectPaths.contains(p) {
                inspectPaths.append(p)
            }
        }
        let inspections = inspectPaths.map { inspect(linkPath: $0, currentExecutable: currentExec) }
        let brewCask = BrewCask.installedCask(
            bundleURL: UpdateInstaller.installedAppURL(),
            caskroomBases: [
                URL(fileURLWithPath: "/opt/homebrew/Caskroom"),
                URL(fileURLWithPath: "/usr/local/Caskroom")
            ]
        )?.cask
        let normalizedLocalBin = URL(fileURLWithPath: defaultBinDir).standardized.path
        let hasLocalBin = pathEntries.contains { URL(fileURLWithPath: expandedPath($0)).standardized.path == normalizedLocalBin }
        return CLIDoctorReport(
            currentExecutable: currentExec,
            brewCask: brewCask,
            resolvedOnPATH: foundOnPATH.first,
            shadowedPaths: Array(foundOnPATH.dropFirst()),
            candidates: inspections,
            pathIncludesLocalBin: hasLocalBin
        )
    }

    static func pathHintIfMissing(dirPath: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let normalizedDir = URL(fileURLWithPath: dirPath).standardized.path
        let entries = (environment["PATH"] ?? "").split(separator: ":").map {
            URL(fileURLWithPath: expandedPath(String($0))).standardized.path
        }
        if entries.contains(normalizedDir) { return nil }
        return "Add `export PATH=\"\(dirPath):$PATH\"` to your shell profile (~/.zshrc)."
    }
}
