import Darwin
import Foundation

struct ObservationalUpdateCheck: Sendable, Equatable {
    let installedVersion: String
    let channel: UpdateChannel
    let updateAvailable: Bool
    let availableUpdate: AvailableUpdate?
    let message: String
    let checkedAt: Date
}

enum ReleaseLookup {
    static let defaultAPIBaseURL = URL(string: "https://api.github.com/repos/aashutoshrathi/toki")!

    static func check(
        channel: UpdateChannel,
        currentVersion: String = UpdateChecker.installedVersion,
        apiBaseURL: URL = defaultAPIBaseURL,
        session: URLSession = .shared,
        mockVersion: String? = ProcessInfo.processInfo.environment["TOKI_MOCK_UPDATE_VERSION"]
    ) async throws -> ObservationalUpdateCheck {
        let now = Date()
        if let mockVersion {
            let version = UpdateChecker.normalizedVersion(mockVersion)
            let baseVersion = UpdateChecker.baseVersion(from: version)
            if UpdateChecker.isNewerVersion(version, than: currentVersion),
               let url = URL(string: "https://github.com/aashutoshrathi/toki/releases/tag/v\(version)"),
               let downloadURL = URL(string: "https://github.com/aashutoshrathi/toki/releases/download/v\(version)/Toki_\(baseVersion)_\(UpdateChecker.preferredArchitecture.rawValue).dmg") {
                let update = AvailableUpdate(
                    version: version,
                    releaseURL: url,
                    downloadURL: downloadURL,
                    isPrerelease: version.contains("-"),
                    whyUpdate: ProcessInfo.processInfo.environment["TOKI_MOCK_UPDATE_NOTES"].flatMap(UpdateChecker.whyUpdateLine(fromNotes:))
                )
                return ObservationalUpdateCheck(
                    installedVersion: currentVersion,
                    channel: channel,
                    updateAvailable: true,
                    availableUpdate: update,
                    message: "Toki \(version) is available.",
                    checkedAt: now
                )
            }
            return ObservationalUpdateCheck(
                installedVersion: currentVersion,
                channel: channel,
                updateAvailable: false,
                availableUpdate: nil,
                message: "Toki is up to date.",
                checkedAt: now
            )
        }

        let release = try await fetchCandidateRelease(channel: channel, apiBaseURL: apiBaseURL, session: session)
        guard let release else {
            return ObservationalUpdateCheck(
                installedVersion: currentVersion,
                channel: channel,
                updateAvailable: false,
                availableUpdate: nil,
                message: "No release found for channel \(channel.rawValue).",
                checkedAt: now
            )
        }

        let releaseVersion = UpdateChecker.normalizedVersion(release.tagName)
        guard let asset = UpdateChecker.selectDMGAsset(from: release.assets, releaseVersion: releaseVersion) else {
            return ObservationalUpdateCheck(
                installedVersion: currentVersion,
                channel: channel,
                updateAvailable: false,
                availableUpdate: nil,
                message: "The latest release has no compatible DMG for this Mac.",
                checkedAt: now
            )
        }
        guard release.htmlURL.scheme == "https",
              release.htmlURL.host == "github.com",
              asset.browserDownloadURL.scheme == "https",
              asset.browserDownloadURL.host == "github.com" else {
            throw LocalizedErrorMessage("The release metadata is not trusted.")
        }

        guard UpdateChecker.isNewerVersion(releaseVersion, than: currentVersion) else {
            return ObservationalUpdateCheck(
                installedVersion: currentVersion,
                channel: channel,
                updateAvailable: false,
                availableUpdate: nil,
                message: "Toki is up to date.",
                checkedAt: now
            )
        }

        let update = AvailableUpdate(
            version: releaseVersion,
            releaseURL: release.htmlURL,
            downloadURL: asset.browserDownloadURL,
            isPrerelease: release.prerelease,
            digest: asset.digest,
            whyUpdate: release.body.flatMap(UpdateChecker.whyUpdateLine(fromNotes:))
        )
        return ObservationalUpdateCheck(
            installedVersion: currentVersion,
            channel: channel,
            updateAvailable: true,
            availableUpdate: update,
            message: "Toki \(releaseVersion) is available.",
            checkedAt: now
        )
    }

    private static func fetchCandidateRelease(
        channel: UpdateChannel,
        apiBaseURL: URL,
        session: URLSession
    ) async throws -> GitHubRelease? {
        if channel == .stable {
            let url = apiBaseURL.appendingPathComponent("releases/latest")
            let data = try await fetchData(url: url, session: session)
            return try JSONDecoder().decode(GitHubRelease.self, from: data)
        }
        let url = URL(string: apiBaseURL.appendingPathComponent("releases").absoluteString + "?per_page=20")!
        let data = try await fetchData(url: url, session: session)
        let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        return releases
            .filter { !$0.draft }
            .max {
                UpdateChecker.compareVersions(
                    UpdateChecker.normalizedVersion($0.tagName),
                    UpdateChecker.normalizedVersion($1.tagName)
                ) == .orderedAscending
            }
    }

    private static func fetchData(url: URL, session: URLSession) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(appUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LocalizedErrorMessage("Invalid response from GitHub releases API.")
        }
        if http.statusCode == 429 {
            throw HTTPStatusError(statusCode: 429, body: "GitHub API rate limit exceeded")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw HTTPStatusError(statusCode: http.statusCode, body: String(data: data.prefix(200), encoding: .utf8) ?? "")
        }
        return data
    }
}

struct UpdateOperationRecord: Codable, Sendable, Equatable {
    let id: String
    let kind: String
    let fromVersion: String
    let targetVersion: String?
    let targetChannel: String?
    var status: String
    var message: String
    let createdAt: String
    var updatedAt: String
    let ownerPID: Int32?
    var handoffPID: Int32?
    var targetAppPath: String?

    init(
        id: String,
        kind: String,
        fromVersion: String,
        targetVersion: String?,
        targetChannel: String?,
        status: String,
        message: String,
        createdAt: String,
        updatedAt: String,
        ownerPID: Int32? = nil,
        handoffPID: Int32? = nil,
        targetAppPath: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.fromVersion = fromVersion
        self.targetVersion = targetVersion
        self.targetChannel = targetChannel
        self.status = status
        self.message = message
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.ownerPID = ownerPID
        self.handoffPID = handoffPID
        self.targetAppPath = targetAppPath
    }

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case fromVersion = "from_version"
        case targetVersion = "target_version"
        case targetChannel = "target_channel"
        case status
        case message
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case ownerPID = "owner_pid"
        case handoffPID = "handoff_pid"
        case targetAppPath = "target_app_path"
    }
}

enum UpdateOperationStore {
    private static func withFileLock<T>(for url: URL, exclusive: Bool, _ body: () throws -> T) -> T? {
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let lockURL = url.appendingPathExtension("lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        guard flock(fd, exclusive ? LOCK_EX : LOCK_SH) == 0 else { return nil }
        defer { _ = flock(fd, LOCK_UN) }
        return try? body()
    }

    private static func loadAllUnlocked(at url: URL) -> [UpdateOperationRecord] {
        guard let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([UpdateOperationRecord].self, from: data) else {
            return []
        }
        return records
    }

    static func loadAll(at url: URL) -> [UpdateOperationRecord] {
        withFileLock(for: url, exclusive: false) {
            loadAllUnlocked(at: url)
        } ?? []
    }

    @discardableResult
    static func save(_ record: UpdateOperationRecord, at url: URL) -> Bool {
        withFileLock(for: url, exclusive: true) {
            var records = loadAllUnlocked(at: url)
            if let index = records.firstIndex(where: { $0.id == record.id }) {
                records[index] = record
            } else {
                records.append(record)
            }
            if records.count > 20 {
                records = Array(records.suffix(20))
            }
            let data = try JSONEncoder().encode(records)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try SecureStore.write(data: data, to: url)
            return true
        } ?? false
    }

    static func record(id: String, at url: URL) -> UpdateOperationRecord? {
        loadAll(at: url).first { $0.id == id }
    }

    static func markInProgress(
        id: String,
        message: String,
        handoffPID: Int32? = nil,
        targetAppPath: String? = nil,
        at url: URL
    ) {
        _ = withFileLock(for: url, exclusive: true) {
            var records = loadAllUnlocked(at: url)
            guard let index = records.firstIndex(where: { $0.id == id }),
                  records[index].status == "accepted" || records[index].status == "in_progress" else { return }
            records[index].status = "in_progress"
            records[index].message = message
            if let handoffPID {
                records[index].handoffPID = handoffPID
            }
            if let targetAppPath {
                records[index].targetAppPath = targetAppPath
            }
            records[index].updatedAt = CLIDateFormatter.iso8601UTC(Date())
            let data = try JSONEncoder().encode(records)
            try SecureStore.write(data: data, to: url)
        }
    }

    static func markFailedForHandoff(parentPID: Int32, targetVersion: String, message: String, at url: URL) {
        _ = withFileLock(for: url, exclusive: true) {
            var records = loadAllUnlocked(at: url)
            let normalizedTarget = UpdateChecker.normalizedVersion(targetVersion)
            let now = CLIDateFormatter.iso8601UTC(Date())
            var changed = false
            for index in records.indices where records[index].status == "accepted" || records[index].status == "in_progress" {
                guard records[index].kind == "install",
                      records[index].ownerPID == parentPID,
                      let target = records[index].targetVersion,
                      UpdateChecker.normalizedVersion(target) == normalizedTarget else { continue }
                records[index].status = "failed"
                records[index].message = message
                records[index].updatedAt = now
                changed = true
            }
            if changed {
                let data = try JSONEncoder().encode(records)
                try SecureStore.write(data: data, to: url)
            }
        }
    }

    static func markFailed(id: String, message: String, at url: URL) {
        _ = withFileLock(for: url, exclusive: true) {
            var records = loadAllUnlocked(at: url)
            guard let index = records.firstIndex(where: { $0.id == id }) else { return }
            records[index].status = "failed"
            records[index].message = message
            records[index].updatedAt = CLIDateFormatter.iso8601UTC(Date())
            let data = try JSONEncoder().encode(records)
            try SecureStore.write(data: data, to: url)
        }
    }

    static func markCompleted(id: String, message: String, at url: URL) {
        _ = withFileLock(for: url, exclusive: true) {
            var records = loadAllUnlocked(at: url)
            guard let index = records.firstIndex(where: { $0.id == id }) else { return }
            records[index].status = "completed"
            records[index].message = message
            records[index].updatedAt = CLIDateFormatter.iso8601UTC(Date())
            let data = try JSONEncoder().encode(records)
            try SecureStore.write(data: data, to: url)
        }
    }

    static func reconcilePending(
        currentVersion: String,
        installedCask: String? = nil,
        currentChannel: UpdateChannel? = nil,
        installFailureMessage: String? = nil,
        failedOperationID: String? = nil,
        failedTargetVersion: String? = nil,
        activeOperationID: String? = nil,
        isAppStartup: Bool = false,
        isProcessAlive: (Int32) -> Bool = { pid in kill(pid, 0) == 0 || errno == EPERM },
        installedBundleVersion: (String?) -> String? = { path in
            let appURL = path.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? UpdateInstaller.installedAppURL()
            return UpdateInstaller.bundleVersion(at: appURL)
        },
        at url: URL
    ) {
        _ = withFileLock(for: url, exclusive: true) {
            var records = loadAllUnlocked(at: url)
            var changed = false
            let normalizedCurrent = UpdateChecker.normalizedVersion(currentVersion)
            let normalizedFailedTarget = failedTargetVersion.map(UpdateChecker.normalizedVersion)
            let now = CLIDateFormatter.iso8601UTC(Date())
            for index in records.indices where records[index].status == "accepted" || records[index].status == "in_progress" {
                let isOrphanedOwner: Bool
                if records[index].id == activeOperationID {
                    isOrphanedOwner = false
                } else if let pid = records[index].ownerPID {
                    isOrphanedOwner = !isProcessAlive(pid)
                } else {
                    isOrphanedOwner = isAppStartup
                }

                let handoffEnded: Bool
                if let handoffPID = records[index].handoffPID {
                    handoffEnded = !isProcessAlive(handoffPID)
                } else {
                    handoffEnded = true
                }

                if records[index].kind == "cask_switch",
                   let targetChannelRaw = records[index].targetChannel,
                   let targetChannel = UpdateChannel(rawValue: targetChannelRaw) {
                    let expectedCask = BrewCask.cask(for: targetChannel)
                    if installedCask == expectedCask {
                        records[index].status = "completed"
                        records[index].message = "Switched to \(targetChannel.rawValue) channel."
                        records[index].updatedAt = now
                        changed = true
                    } else if isOrphanedOwner && (records[index].status == "accepted" || handoffEnded) {
                        records[index].status = "failed"
                        records[index].message = "Toki exited before completing the Homebrew cask switch to \(expectedCask)."
                        records[index].updatedAt = now
                        changed = true
                    }
                    continue
                }
                if let target = records[index].targetVersion {
                    let normalizedTarget = UpdateChecker.normalizedVersion(target)
                    if normalizedCurrent == normalizedTarget {
                        records[index].status = "completed"
                        records[index].message = "Toki restarted on version \(normalizedCurrent)."
                        records[index].updatedAt = now
                        changed = true
                    } else if let installFailureMessage,
                              handoffEnded,
                              (failedOperationID == records[index].id
                                || (failedOperationID == nil && normalizedFailedTarget == normalizedTarget)) {
                        records[index].status = "failed"
                        records[index].message = installFailureMessage
                        records[index].updatedAt = now
                        changed = true
                    } else if isOrphanedOwner && records[index].status == "accepted" {
                        records[index].status = "failed"
                        records[index].message = "Toki exited before handing off the update to \(normalizedTarget)."
                        records[index].updatedAt = now
                        changed = true
                    } else if isOrphanedOwner && handoffEnded {
                        if !isAppStartup,
                           let onDisk = installedBundleVersion(records[index].targetAppPath),
                           UpdateChecker.normalizedVersion(onDisk) == normalizedTarget {
                            continue
                        }
                        records[index].status = "failed"
                        records[index].message = isAppStartup
                            ? "Toki restarted without completing the update to \(normalizedTarget)."
                            : "Update helper exited without completing the update to \(normalizedTarget)."
                        records[index].updatedAt = now
                        changed = true
                    }
                }
            }
            if changed {
                let data = try JSONEncoder().encode(records)
                try SecureStore.write(data: data, to: url)
            }
        }
    }
}
