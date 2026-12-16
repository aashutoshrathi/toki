import AppKit
import Darwin
import Foundation

enum HostArchitecture: String, Equatable, Sendable {
    case arm64
    case x86_64
}

/// Which GitHub releases the updater is willing to offer.
///
/// Beta maps onto GitHub prereleases (tags like `v2.5.0-beta.1`). Stable keeps using the
/// `releases/latest` endpoint, which GitHub already restricts to full releases, so stable
/// users never see a prerelease no matter what is published.
enum UpdateChannel: String, CaseIterable, Identifiable {
    case stable
    case beta

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .stable: return "Stable"
        case .beta: return "Beta"
        }
    }
}

struct AvailableUpdate: Equatable {
    let version: String
    let releaseURL: URL
    let downloadURL: URL
    let isPrerelease: Bool
    var digest: String? = nil
    var whyUpdate: String? = nil
}

struct GitHubRelease: Decodable, Sendable {
    struct Asset: Decodable, Equatable, Sendable {
        let name: String
        let browserDownloadURL: URL
        var digest: String? = nil

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case digest
        }
    }

    let tagName: String
    let htmlURL: URL
    let prerelease: Bool
    let draft: Bool
    let assets: [Asset]
    let body: String?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case prerelease
        case draft
        case assets
        case body
    }
}

@MainActor
final class UpdateChecker: ObservableObject {
    typealias InstallHandler = (AvailableUpdate) async throws -> Void
    typealias NotificationHandler = (String, String) async -> String?

    @Published private(set) var availableUpdate: AvailableUpdate?
    @Published private(set) var isInstalling = false
    @Published private(set) var installError: String? {
        didSet {
            if let error = installError, let opID = activeOperationID, let url = activeOperationsURL {
                UpdateOperationStore.markFailed(id: opID, message: error, at: url)
                activeOperationID = nil
            }
        }
    }
    @Published private(set) var isSwitchingCask = false
    @Published private(set) var caskSwitchError: String? {
        didSet {
            if let error = caskSwitchError, let opID = activeOperationID, let url = activeOperationsURL {
                UpdateOperationStore.markFailed(id: opID, message: error, at: url)
                activeOperationID = nil
            }
        }
    }
    @Published private(set) var isChecking = false
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var checkMessage: String?
    @Published private(set) var channel: UpdateChannel
    @Published private(set) var automaticUpdatesEnabled: Bool
    @Published private(set) var completedUpdateVersion: String?

    nonisolated static let updateChannelDefaultsKey = updateChannelKey
    nonisolated static let automaticUpdatesDefaultsKey = automaticUpdatesEnabledKey

    private var activeOperationID: String?
    private var activeOperationsURL: URL?
    private var isPreparingCLIOperation = false
    private var reconciledFailureOperationID: String?
    private var reconciledFailureTargetVersion: String?

    private let session: URLSession
    private let currentVersion: String
    private let latestReleaseURL: URL
    private let releaseListURL: URL
    private let defaults: UserDefaults
    private let mockVersion: String?
    private let installHandler: InstallHandler?
    private let notificationHandler: NotificationHandler
    private var checkTimer: Timer?
    private var channelGeneration = 0
    private var pendingReconciliationFailed = false

    // The full release identity of this build, including any prerelease suffix, so a beta can see
    // the next beta and the eventual stable. Release DMGs carry it in Info.plist; local/dev builds
    // fall back to the marketing version.
    nonisolated static var installedVersion: String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "TokiReleaseVersion") as? String,
              !value.isEmpty else {
            return appVersion
        }
        return value
    }

    init(
        session: URLSession = .shared,
        currentVersion: String = UpdateChecker.installedVersion,
        apiBaseURL: URL = URL(string: "https://api.github.com/repos/aashutoshrathi/toki")!,
        defaults: UserDefaults = .standard,
        mockVersion: String? = ProcessInfo.processInfo.environment["TOKI_MOCK_UPDATE_VERSION"],
        installHandler: InstallHandler? = nil,
        notificationHandler: @escaping NotificationHandler = { title, body in
            await NotificationDelivery.deliver(title: title, body: body)
        }
    ) {
        self.session = session
        self.currentVersion = currentVersion
        self.latestReleaseURL = apiBaseURL.appendingPathComponent("releases/latest")
        // Enough pages of history that a stable release stays visible behind a run of betas;
        // the newest published release is first, so 20 is generous.
        self.releaseListURL = URL(string: apiBaseURL.appendingPathComponent("releases").absoluteString + "?per_page=20")!
        self.defaults = defaults
        self.mockVersion = mockVersion
        self.installHandler = installHandler
        self.notificationHandler = notificationHandler
        self.channel = UpdateChannel(rawValue: defaults.string(forKey: updateChannelKey) ?? "") ?? .stable
        let automaticEnabled = defaults.object(forKey: automaticUpdatesEnabledKey) as? Bool ?? true
        self.automaticUpdatesEnabled = automaticEnabled
        if defaults.object(forKey: automaticUpdatesEnabledKey) == nil {
            defaults.set(true, forKey: automaticUpdatesEnabledKey)
        }
        let normalizedCurrentVersion = Self.normalizedVersion(currentVersion)
        self.completedUpdateVersion = defaults.string(forKey: completedUpdateVersionKey)
            .map(Self.normalizedVersion)
        if let completedUpdateVersion, completedUpdateVersion == normalizedCurrentVersion {
            defaults.set(completedUpdateVersion, forKey: completedUpdateVersionKey)
        } else if completedUpdateVersion != nil {
            dismissCompletedUpdate()
        }
        lastCheckedAt = defaults.object(forKey: lastUpdateCheckKey) as? Date
        pendingReconciliationFailed = reconcilePendingUpdate()
    }

    var installedCaskName: String? {
        brewInstall()?.cask
    }

    var isBrewManaged: Bool {
        brewInstall() != nil
    }

    func reconcileUpdateOperations(at customURL: URL? = nil, isAppStartup: Bool = false) {
        let targetURL = customURL ?? (try? RuntimeDirectory.resolve().operationsURL)
        guard let targetURL else { return }
        UpdateOperationStore.reconcilePending(
            currentVersion: currentVersion,
            installedCask: installedCaskName,
            currentChannel: channel,
            installFailureMessage: pendingReconciliationFailed ? installError : nil,
            failedOperationID: reconciledFailureOperationID,
            failedTargetVersion: reconciledFailureTargetVersion,
            activeOperationID: activeOperationID,
            isAppStartup: isAppStartup,
            at: targetURL
        )
    }

    private func markActiveOperationInProgress(
        message: String,
        handoffPID: Int32? = nil,
        targetAppPath: String? = nil
    ) {
        guard let opID = activeOperationID, let url = activeOperationsURL else { return }
        UpdateOperationStore.markInProgress(
            id: opID,
            message: message,
            handoffPID: handoffPID,
            targetAppPath: targetAppPath,
            at: url
        )
    }

    func startInstallFromCLI(expectedVersion: String?, operationsURL: URL) async -> Result<UpdateOperationRecord, CLICommandFailure> {
        guard !isInstalling, !isSwitchingCask, !isPreparingCLIOperation, activeOperationID == nil else {
            return .failure(CLICommandFailure(
                command: "update install",
                source: "app",
                code: "busy",
                message: "Another update or channel switch is already in progress.",
                exitCode: .preconditionFailed
            ))
        }
        isPreparingCLIOperation = true
        defer { isPreparingCLIOperation = false }
        let startingChannel = channel
        let startingChannelGeneration = channelGeneration
        let check: ObservationalUpdateCheck
        do {
            check = try await ReleaseLookup.check(
                channel: startingChannel,
                currentVersion: currentVersion,
                session: session,
                mockVersion: mockVersion
            )
        } catch {
            return .failure(CLICommandFailure(
                command: "update install",
                source: "app",
                code: "provider_unavailable",
                message: error.localizedDescription,
                exitCode: .operationFailed
            ))
        }
        guard !isInstalling, !isSwitchingCask, activeOperationID == nil else {
            return .failure(CLICommandFailure(
                command: "update install",
                source: "app",
                code: "busy",
                message: "Another update or channel switch is already in progress.",
                exitCode: .preconditionFailed
            ))
        }
        guard channel == startingChannel, channelGeneration == startingChannelGeneration else {
            return .failure(CLICommandFailure(
                command: "update install",
                source: "app",
                code: "stale_target",
                message: "Update channel changed while checking releases. Retry `toki update install`.",
                exitCode: .preconditionFailed
            ))
        }
        guard let update = check.availableUpdate else {
            return .failure(CLICommandFailure(
                command: "update install",
                source: "app",
                code: "up_to_date",
                message: check.message,
                exitCode: .ok
            ))
        }
        if let expectedVersion {
            let normalizedExpected = Self.normalizedVersion(expectedVersion)
            guard normalizedExpected == Self.normalizedVersion(update.version) else {
                return .failure(CLICommandFailure(
                    command: "update install",
                    source: "app",
                    code: "stale_target",
                    message: "Requested version \(normalizedExpected) does not match available release \(update.version).",
                    exitCode: .preconditionFailed
                ))
            }
        }
        if let install = brewInstall(), !BrewCask.canDeliver(cask: install.cask, isPrerelease: update.isPrerelease) {
            return .failure(CLICommandFailure(
                command: "update install",
                source: "app",
                code: "channel_mismatch",
                message: "Beta builds ship in the \(BrewCask.betaCask) cask. Run `toki update channel set beta --yes` first.",
                exitCode: .preconditionFailed
            ))
        }

        let now = CLIDateFormatter.iso8601UTC(Date())
        let opID = UUID().uuidString.lowercased()
        let record = UpdateOperationRecord(
            id: opID,
            kind: "install",
            fromVersion: currentVersion,
            targetVersion: update.version,
            targetChannel: channel.rawValue,
            status: "accepted",
            message: "Installing Toki \(update.version); app will restart when ready.",
            createdAt: now,
            updatedAt: now,
            ownerPID: ProcessInfo.processInfo.processIdentifier
        )
        guard UpdateOperationStore.save(record, at: operationsURL) else {
            return .failure(CLICommandFailure(
                command: "update install",
                source: "app",
                code: "write_failed",
                message: "Could not persist update operation state before starting install.",
                exitCode: .operationFailed
            ))
        }
        isInstalling = true
        installError = nil
        activeOperationID = opID
        activeOperationsURL = operationsURL
        availableUpdate = update
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            self?.beginInstall(update, automatic: false, alreadyReserved: true)
        }
        return .success(record)
    }

    func setChannelFromCLI(_ newChannel: UpdateChannel, operationsURL: URL) -> Result<UpdateOperationRecord?, CLICommandFailure> {
        guard !isInstalling, !isSwitchingCask, !isPreparingCLIOperation, activeOperationID == nil else {
            return .failure(CLICommandFailure(
                command: "update channel set",
                source: "app",
                code: "busy",
                message: "Another update or channel switch is already in progress.",
                exitCode: .preconditionFailed
            ))
        }
        if newChannel == channel {
            return .success(nil)
        }
        let targetCask = BrewCask.cask(for: newChannel)
        if let install = brewInstall(), install.cask != targetCask {
            let now = CLIDateFormatter.iso8601UTC(Date())
            let opID = UUID().uuidString.lowercased()
            let record = UpdateOperationRecord(
                id: opID,
                kind: "cask_switch",
                fromVersion: currentVersion,
                targetVersion: nil,
                targetChannel: newChannel.rawValue,
                status: "accepted",
                message: "Switching Homebrew cask from \(install.cask) to \(targetCask).",
                createdAt: now,
                updatedAt: now,
                ownerPID: ProcessInfo.processInfo.processIdentifier
            )
            guard UpdateOperationStore.save(record, at: operationsURL) else {
                return .failure(CLICommandFailure(
                    command: "update channel set",
                    source: "app",
                    code: "write_failed",
                    message: "Could not persist cask-switch operation state before starting switch.",
                    exitCode: .operationFailed
                ))
            }
            isSwitchingCask = true
            caskSwitchError = nil
            activeOperationID = opID
            activeOperationsURL = operationsURL
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                self?.setChannel(newChannel, alreadyReserved: true)
            }
            return .success(record)
        }
        setChannel(newChannel)
        return .success(nil)
    }

    func startAutomaticChecks() {
        reconcileUpdateOperations(isAppStartup: true)
        deliverCompletionNotificationIfNeeded()
        adoptChannelOfInstalledCask()
        if mockVersion != nil {
            runCheck()
            return
        }
        if pendingReconciliationFailed {
            pendingReconciliationFailed = false
            runCheck()
            return
        }
        let elapsed = Date().timeIntervalSince(lastCheckedAt ?? .distantPast)
        if elapsed >= updateCheckInterval {
            runCheck()
        } else {
            scheduleNextCheck()
        }
    }

    func checkNow() {
        runCheck(isManual: true)
    }

    func setAutomaticUpdatesEnabled(_ enabled: Bool) {
        guard enabled != automaticUpdatesEnabled else { return }
        automaticUpdatesEnabled = enabled
        defaults.set(enabled, forKey: automaticUpdatesEnabledKey)
        if enabled, mockVersion == nil {
            runCheck()
        }
    }

    func dismissCompletedUpdate() {
        completedUpdateVersion = nil
        defaults.removeObject(forKey: completedUpdateVersionKey)
        defaults.removeObject(forKey: completedNotificationVersionKey)
    }

    /// Switching channels re-checks immediately: the point of opting into beta is to get the
    /// prerelease now, not at the next five-minute tick. The stale offer is cleared first so a
    /// beta banner can't linger after switching back to stable.
    func setChannel(_ newChannel: UpdateChannel, alreadyReserved: Bool = false) {
        if !alreadyReserved {
            guard newChannel != channel, !isSwitchingCask, !isInstalling, !isPreparingCLIOperation else { return }
        } else {
            guard newChannel != channel else {
                isSwitchingCask = false
                activeOperationID = nil
                return
            }
        }
        channelGeneration += 1
        storeChannel(newChannel)
        availableUpdate = nil
        caskSwitchError = nil

        // A brew install follows its cask, not this preference, so the picker has to move
        // the install too or the two silently disagree.
        let target = BrewCask.cask(for: newChannel)
        guard let install = brewInstall(), install.cask != target else {
            isSwitchingCask = false
            activeOperationID = nil
            checkNow()
            return
        }
        isSwitchingCask = true
        Task { await performCaskSwitch(install: install, target: target) }
    }

    /// The reverse of `setChannel`: a cask swapped with brew directly moves the preference
    /// with it. The cask is the authority, since it decides what brew will install.
    private func adoptChannelOfInstalledCask() {
        guard !isSwitchingCask, let install = brewInstall() else { return }
        let owned = BrewCask.channel(for: install.cask)
        guard owned != channel else { return }
        channelGeneration += 1
        storeChannel(owned)
        availableUpdate = nil
    }

    private func storeChannel(_ newChannel: UpdateChannel) {
        channel = newChannel
        installError = nil
        defaults.set(newChannel.rawValue, forKey: updateChannelKey)
    }

    private func brewInstall() -> BrewCaskInstall? {
        BrewCask.installedCask(
            bundleURL: Bundle.main.bundleURL,
            caskroomBases: [
                URL(fileURLWithPath: "/opt/homebrew/Caskroom"),
                URL(fileURLWithPath: "/usr/local/Caskroom"),
            ]
        )
    }

    private func performCaskSwitch(install: BrewCaskInstall, target: String) async {
        // Best effort: a Homebrew without the trust gate has no `trust` command either, and a
        // failure here is not a failed switch. The commands below report the real outcome.
        _ = await BrewCask.run(BrewCask.trustCommand(for: target), brewBinary: install.brewBinary)

        let appURL = UpdateInstaller.installedAppURL()
        var uninstalled = false
        for command in BrewCask.switchCommands(from: install.cask, to: target) {
            if command == BrewCask.refreshCommand {
                let refresh = await BrewCask.run(command, brewBinary: install.brewBinary)
                if !refresh.succeeded {
                    DiagnosticLogger.shared.record(
                        .warning, component: "updater", code: "brew_update_failed",
                        detail: "reason=\(BrewCask.failureReason(refresh.output) ?? "unknown")"
                    )
                }
                continue
            }
            let result = await BrewCask.run(command, brewBinary: install.brewBinary, environment: BrewCask.pinnedTapEnvironment)
            // An uninstall can remove the bundle and then fail (or time out) before updating
            // the receipt. Treat any attempt as "may be removed" so recovery checks the disk.
            if BrewCask.isUninstall(command) {
                uninstalled = true
            }
            guard result.succeeded else {
                await recoverFromFailedCaskSwitch(
                    install: install, target: target, uninstalled: uninstalled, appURL: appURL, failure: result
                )
                return
            }
        }
        isSwitchingCask = false
        // The bundle on disk is a different build now, so the running process is stale.
        guard let relaunchPID = relaunchAfterBrewChange() else {
            caskSwitchError = "Switched to the \(target) cask. Reopen Toki to finish."
            return
        }
        markActiveOperationInProgress(message: "Switched to the \(target) cask; relaunching Toki.", handoffPID: relaunchPID)
        NSApp.terminate(nil)
    }

    /// The uninstall runs before the install, so a failure after it can leave no app on disk at
    /// all. Reinstalling what was there is the only way back, and the preference follows it so
    /// the picker keeps describing what is installed.
    private func recoverFromFailedCaskSwitch(
        install: BrewCaskInstall,
        target: String,
        uninstalled: Bool,
        appURL: URL,
        failure: BrewCaskResult
    ) async {
        let reason = BrewCask.failureReason(failure.output)
        storeChannel(BrewCask.channel(for: install.cask))
        defer { isSwitchingCask = false }

        guard uninstalled else {
            DiagnosticLogger.shared.record(
                .error, component: "updater", code: "cask_switch_failed",
                detail: "to=\(target) uninstalled=false reason=\(reason ?? "unknown")"
            )
            caskSwitchError = [
                "Couldn't switch to the \(target) cask, so nothing changed.", reason,
            ].compactMap { $0 }.joined(separator: " ")
            return
        }

        let caskroom = URL(fileURLWithPath: install.brewPrefix).appendingPathComponent("Caskroom", isDirectory: true)
        let appExists = FileManager.default.fileExists(atPath: appURL.path)
        let registeredCask = BrewCask.installedCask(bundleURL: appURL, caskroomBases: [caskroom])?.cask
        if appExists, registeredCask == install.cask {
            // The uninstall failed before removing anything. Running install here would let
            // Homebrew upgrade the original cask and replace the running app while the user
            // is told nothing changed.
            DiagnosticLogger.shared.record(
                .error, component: "updater", code: "cask_switch_failed",
                detail: "to=\(target) uninstalled=true intact=true reason=\(reason ?? "unknown")"
            )
            caskSwitchError = [
                "Couldn't switch to the \(target) cask, so nothing changed.", reason,
            ].compactMap { $0 }.joined(separator: " ")
            return
        }
        let appMissing = !appExists
        let recovery = BrewCask.recoveryCommand(
            for: install.cask,
            appDir: appURL.deletingLastPathComponent().path,
            reinstall: appMissing
        )
        let restored = await BrewCask.run(recovery, brewBinary: install.brewBinary).succeeded
        let restoredOnDisk = FileManager.default.fileExists(atPath: appURL.path)
        let restoredCask = BrewCask.installedCask(bundleURL: appURL, caskroomBases: [caskroom])?.cask
        let restoredCorrectly = restored && restoredOnDisk && restoredCask == install.cask
        DiagnosticLogger.shared.record(
            .error, component: "updater", code: "cask_switch_failed",
            detail: "to=\(target) uninstalled=true restored=\(restored) onDisk=\(restoredOnDisk) cask=\(restoredCask ?? "none") reason=\(reason ?? "unknown")"
        )
        caskSwitchError = restoredCorrectly
            ? [
                "Couldn't switch to the \(target) cask, so nothing changed.", reason,
            ].compactMap { $0 }.joined(separator: " ")
            : "Switching to the \(target) cask failed and Toki may be gone from Applications. Run `brew install --cask \(BrewCask.qualified(target))`."
    }


    func dismiss() {
        guard let availableUpdate else { return }
        defaults.set(availableUpdate.version, forKey: dismissedVersionKey)
        installError = nil
        self.availableUpdate = nil
    }

    /// Hides this version's banner for a while rather than for good.
    ///
    /// Dismissing was all-or-nothing: the only way to clear the banner was to skip the version
    /// entirely, so anyone who wanted to update later - just not now - had to either leave it on
    /// screen or silently opt out of the release. Snoozing is recorded against the version, so a
    /// newer release still surfaces immediately instead of inheriting the quiet period.
    func snooze(hours: Int = 6) {
        guard let availableUpdate else { return }
        defaults.set(availableUpdate.version, forKey: snoozedVersionKey)
        defaults.set(Date().addingTimeInterval(TimeInterval(hours) * 3600), forKey: snoozedUntilKey)
        installError = nil
        self.availableUpdate = nil
    }

    /// Extracted so the window logic is testable without waiting six hours.
    ///
    /// nonisolated: pure comparison over values. Without it the method inherits the class's
    /// MainActor isolation and cannot be called from a synchronous test.
    nonisolated static func isSnoozed(
        version: String,
        snoozedVersion: String?,
        snoozedUntil: Date?,
        now: Date = Date()
    ) -> Bool {
        guard snoozedVersion == version, let snoozedUntil else { return false }
        return now < snoozedUntil
    }

    func openRelease() {
        guard let url = availableUpdate?.releaseURL else { return }
        NSWorkspace.shared.open(url)
    }

    func installUpdate() {
        guard let availableUpdate, !isInstalling, !isSwitchingCask, !isChecking else { return }
        beginInstall(availableUpdate, automatic: false)
    }

    private func beginInstall(_ update: AvailableUpdate, automatic: Bool, alreadyReserved: Bool = false) {
        if !alreadyReserved {
            guard !isInstalling, !isSwitchingCask else { return }
        }
        isInstalling = true
        installError = nil
        if automatic {
            defaults.set(update.version, forKey: attemptedUpdateVersionKey)
        }
        if let installHandler {
            persistPendingUpdate(target: update.version)
            markActiveOperationInProgress(message: "Installing Toki \(update.version).")
            Task {
                do {
                    try await installHandler(update)
                    activeOperationID = nil
                    isInstalling = false
                } catch {
                    clearPendingUpdate()
                    installError = error.localizedDescription
                    isInstalling = false
                }
            }
            return
        }
        guard !startBrewHandoff(for: update) else { return }

        Task {
            do {
                let prepared = try await UpdateInstaller.prepare(
                    downloadURL: update.downloadURL,
                    expectedVersion: update.version,
                    expectedDigest: update.digest
                )
                persistPendingUpdate(target: update.version)
                let helperPID = try UpdateInstaller.launchHelper(for: prepared)
                markActiveOperationInProgress(
                    message: "Handed off Toki \(update.version) to updater; restarting.",
                    handoffPID: helperPID,
                    targetAppPath: prepared.targetAppURL.path
                )
                NSApp.terminate(nil)
            } catch {
                clearPendingUpdate()
                DiagnosticLogger.shared.record(.error, component: "updater", code: "install_failed", detail: diagnosticErrorDetail(error))
                installError = error.localizedDescription
                isInstalling = false
            }
        }
    }

    /// A cask-installed copy must be upgraded by brew, not swapped underneath it: the DMG
    /// path would desync brew's receipt and the next `brew upgrade` would clobber this
    /// newer build with the cask's older one. Returns true once the install belongs to brew
    /// - handed over or refused - so the DMG path does not also run.
    private func startBrewHandoff(for update: AvailableUpdate) -> Bool {
        guard let install = brewInstall() else { return false }

        guard BrewCask.canDeliver(cask: install.cask, isPrerelease: update.isPrerelease) else {
            failBrewHandoff(
                code: "brew_channel_mismatch",
                message: "Beta builds ship in the \(BrewCask.betaCask) cask. Pick Beta in Settings > Updates to move this install onto it."
            )
            return true
        }
        Task { await installViaBrew(install: install, update: update) }
        return true
    }

    private func installViaBrew(install: BrewCaskInstall, update: AvailableUpdate) async {
        let cask = install.cask
        let upgrade = BrewCask.upgradeCommand(for: cask)
        var result = await BrewCask.run(upgrade, brewBinary: install.brewBinary)
        if result.timedOut {
            failBrewTimeout(result, cask: cask)
            return
        }
        guard result.status != nil else {
            failBrewHandoff(
                code: "brew_missing",
                message: "Couldn't run \(install.brewBinary). \(BrewCask.recoveryAdvice(for: cask))"
            )
            return
        }

        // brew can finish happily having done nothing at all: its copy of the tap is refreshed
        // on a timer, so for a while after a release it still believes the installed version is
        // the newest one there is and says so as a warning, with an exit status of 0. Refreshing
        // and asking once more is what a person would do next, and it costs a slow command only
        // in the case that is otherwise a dead end.
        if result.succeeded, !brewDelivered(update) {
            _ = await BrewCask.run(BrewCask.refreshCommand, brewBinary: install.brewBinary)
            result = await BrewCask.run(upgrade, brewBinary: install.brewBinary)
            if result.timedOut {
                failBrewTimeout(result, cask: cask)
                return
            }
        }

        guard result.succeeded, brewDelivered(update) else {
            // brew's own last word is the useful half of this message ("Not upgrading toki,
            // the latest version is already installed"), but it is a line, not a sentence.
            let reason = BrewCask.failureReason(result.output)
                .map { $0.hasSuffix(".") ? $0 : $0 + "." }
            failBrewHandoff(
                code: "brew_handoff_failed",
                message: [
                    "brew finished but Toki is still \(currentVersion).",
                    reason,
                    BrewCask.recoveryAdvice(for: cask),
                ].compactMap { $0 }.joined(separator: " "),
                detail: "exit=\(result.status.map(String.init) ?? "none") reason=\(reason ?? "unknown")"
            )
            return
        }

        persistPendingUpdate(target: update.version)
        guard let relaunchPID = relaunchAfterBrewChange() else {
            // The upgrade landed but relaunching failed; keep the app up rather than
            // close it, and tell the user how to get the new build running.
            installError = "Toki was updated but couldn't relaunch. Reopen Toki to finish."
            isInstalling = false
            return
        }
        markActiveOperationInProgress(
            message: "Upgraded Homebrew cask to \(update.version); relaunching Toki.",
            handoffPID: relaunchPID,
            targetAppPath: UpdateInstaller.installedAppURL().path
        )
        NSApp.terminate(nil)
    }

    /// Read off disk rather than from the running process: the point is what brew left in
    /// Applications, not what this build was when it launched.
    private func brewDelivered(_ update: AvailableUpdate) -> Bool {
        BrewCask.handoffSucceeded(
            appURL: UpdateInstaller.installedAppURL(),
            expectedVersion: update.version
        )
    }

    private func failBrewHandoff(code: String, message: String, detail: String? = nil) {
        DiagnosticLogger.shared.record(.error, component: "updater", code: code, detail: detail ?? message)
        installError = message
        isInstalling = false
    }

    private func failBrewTimeout(_ result: BrewCaskResult, cask: String) {
        failBrewHandoff(
            code: "brew_timeout",
            message: "brew did not finish in time. \(BrewCask.recoveryAdvice(for: cask))",
            detail: "timedOut=true output=\(result.output.suffix(200))"
        )
    }

    /// Reopens the app after brew replaced the bundle; these casks have no quit/reopen
    /// stanza, so an upgrade or switch would otherwise just close Toki. The waiter is
    /// `/bin/sh`, not Toki's own binary, because a channel switch can install an older
    /// build that need not understand a private flag. It has to outlive this process:
    /// `open` fired any earlier is routed back to the running instance.
    private func relaunchAfterBrewChange() -> Int32? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open "$2""#,
            "sh",
            String(ProcessInfo.processInfo.processIdentifier),
            UpdateInstaller.installedAppURL().path,
        ]
        do {
            try process.run()
            return process.processIdentifier
        } catch {
            DiagnosticLogger.shared.record(.error, component: "updater", code: "brew_relaunch_failed", detail: diagnosticErrorDetail(error))
            return nil
        }
    }

    private func persistPendingUpdate(target: String) {
        defaults.set(Self.normalizedVersion(currentVersion), forKey: pendingUpdateFromVersionKey)
        defaults.set(Self.normalizedVersion(target), forKey: pendingUpdateTargetVersionKey)
        if let activeOperationID {
            defaults.set(activeOperationID, forKey: pendingUpdateOperationIDKey)
        } else {
            defaults.removeObject(forKey: pendingUpdateOperationIDKey)
        }
    }

    private func clearPendingUpdate() {
        defaults.removeObject(forKey: pendingUpdateFromVersionKey)
        defaults.removeObject(forKey: pendingUpdateTargetVersionKey)
        defaults.removeObject(forKey: pendingUpdateOperationIDKey)
    }

    private func reconcilePendingUpdate() -> Bool {
        guard let from = defaults.string(forKey: pendingUpdateFromVersionKey),
              let target = defaults.string(forKey: pendingUpdateTargetVersionKey) else { return false }
        let pendingOpID = defaults.string(forKey: pendingUpdateOperationIDKey)
        clearPendingUpdate()
        let normalizedCurrent = Self.normalizedVersion(currentVersion)
        let normalizedFrom = Self.normalizedVersion(from)
        let normalizedTarget = Self.normalizedVersion(target)
        guard normalizedCurrent == normalizedTarget,
              Self.isNewerVersion(normalizedTarget, than: normalizedFrom) else {
            reconciledFailureOperationID = pendingOpID
            reconciledFailureTargetVersion = normalizedTarget
            installError = "Toki did not start the expected update to \(normalizedTarget). Try Update again."
            return true
        }
        completedUpdateVersion = normalizedTarget
        defaults.set(normalizedTarget, forKey: completedUpdateVersionKey)
        return false
    }

    private func deliverCompletionNotificationIfNeeded() {
        guard let version = completedUpdateVersion,
              defaults.string(forKey: completedNotificationVersionKey)
                .map(Self.normalizedVersion) != version else { return }
        defaults.set(version, forKey: completedNotificationVersionKey)
        Task {
            _ = await notificationHandler(
                "Toki updated to \(version)",
                "Toki restarted successfully after updating."
            )
        }
    }

    private func runCheck(isManual: Bool = false) {
        guard !isInstalling, !isSwitchingCask else { return }
        adoptChannelOfInstalledCask()
        guard !isChecking else { return }
        isChecking = true
        let generation = channelGeneration
        let requestedChannel = channel
        if isManual { checkMessage = nil }

        Task {
            await checkForUpdates(generation: generation, channel: requestedChannel)
            let checkedAt = Date()
            lastCheckedAt = checkedAt
            defaults.set(checkedAt, forKey: lastUpdateCheckKey)
            isChecking = false
            scheduleNextCheck()
            if generation != channelGeneration, !isSwitchingCask {
                runCheck()
            }
        }
    }

    // A repeating timer in the common run loop modes, deliberately.
    //
    // The previous version chained one-shot timers, each scheduling the next from inside its
    // own fire handler. That makes the chain a single point of failure: if any one firing is
    // missed or the timer is invalidated without a successor being scheduled, checking stops
    // permanently and the app sits on a stale update forever - which is exactly the reported
    // symptom of "an update is available and it never notices the newer ones behind it".
    //
    // It was also scheduled in the default run loop mode only, so it could not fire while the
    // popover or a menu was tracking. A repeating timer added to .common survives both: a
    // missed firing is skipped, not fatal, because the next one is already scheduled.
    private func scheduleNextCheck() {
        guard checkTimer == nil else { return }
        let timer = Timer(timeInterval: updateCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.runCheck() }
        }
        // Honour time already elapsed since the last check so a relaunch doesn't restart the
        // full interval; subsequent firings then settle onto the regular cadence.
        let elapsed = Date().timeIntervalSince(lastCheckedAt ?? .distantPast)
        let delay = max(updateCheckInterval - elapsed, 1)
        timer.fireDate = Date().addingTimeInterval(delay)
        // Slack scaled to the time until this firing, not the full interval:
        // an overdue check firing in a second must not also take the
        // five-minute interval's thirty seconds of tolerance.
        timer.tolerance = min(
            TimerCoalescing.tolerance(forInterval: updateCheckInterval),
            delay / 10
        )
        RunLoop.main.add(timer, forMode: .common)
        checkTimer = timer
    }

    private func checkForUpdates(generation: Int, channel: UpdateChannel) async {
        if let mockVersion {
            let version = Self.normalizedVersion(mockVersion)
            let baseVersion = Self.baseVersion(from: version)
            guard Self.isNewerVersion(version, than: currentVersion),
                  let url = URL(string: "https://github.com/aashutoshrathi/toki/releases/tag/v\(version)"),
                  let downloadURL = URL(string: "https://github.com/aashutoshrathi/toki/releases/download/v\(version)/Toki_\(baseVersion)_\(Self.preferredArchitecture.rawValue).dmg") else {
                return
            }
            availableUpdate = AvailableUpdate(
                version: version,
                releaseURL: url,
                downloadURL: downloadURL,
                isPrerelease: version.contains("-"),
                whyUpdate: ProcessInfo.processInfo.environment["TOKI_MOCK_UPDATE_NOTES"].flatMap(Self.whyUpdateLine(fromNotes:))
            )
            checkMessage = nil
            return
        }

        do {
            guard let release = try await fetchCandidateRelease(channel: channel, generation: generation),
                  generation == channelGeneration, channel == self.channel else { return }
            let releaseVersion = Self.normalizedVersion(release.tagName)
            guard let asset = Self.selectDMGAsset(
                from: release.assets,
                releaseVersion: releaseVersion
            ) else {
                availableUpdate = nil
                checkMessage = "The latest release has no compatible DMG for this Mac."
                return
            }
            guard release.htmlURL.scheme == "https", release.htmlURL.host == "github.com",
                  asset.browserDownloadURL.scheme == "https", asset.browserDownloadURL.host == "github.com" else {
                checkMessage = "The release metadata is not trusted."
                return
            }

            guard Self.isNewerVersion(releaseVersion, than: currentVersion) else {
                availableUpdate = nil
                installError = nil
                checkMessage = "Toki is up to date."
                return
            }

            let attemptedVersion = defaults.string(forKey: attemptedUpdateVersionKey)
                .map(Self.normalizedVersion)
            let willAutoInstall = automaticUpdatesEnabled
                && mockVersion == nil
                && attemptedVersion != releaseVersion

            guard willAutoInstall || defaults.string(forKey: dismissedVersionKey) != releaseVersion else {
                availableUpdate = nil
                checkMessage = "Toki \(releaseVersion) was dismissed."
                return
            }

            // Still inside a snooze window for this exact version. Checks keep running - only
            // the banner is withheld - so the moment a newer release lands it surfaces normally.
            if !willAutoInstall && Self.isSnoozed(
                version: releaseVersion,
                snoozedVersion: defaults.string(forKey: snoozedVersionKey),
                snoozedUntil: defaults.object(forKey: snoozedUntilKey) as? Date
            ) {
                availableUpdate = nil
                checkMessage = "Toki \(releaseVersion) is snoozed."
                return
            }

            let update = AvailableUpdate(
                version: releaseVersion,
                releaseURL: release.htmlURL,
                downloadURL: asset.browserDownloadURL,
                isPrerelease: release.prerelease,
                digest: asset.digest,
                whyUpdate: release.body.flatMap(Self.whyUpdateLine(fromNotes:))
            )
            availableUpdate = update
            checkMessage = nil
            if willAutoInstall, !isSwitchingCask {
                beginInstall(update, automatic: true)
            }
        } catch {
            guard generation == channelGeneration, channel == self.channel else { return }
            DiagnosticLogger.shared.record(.warning, component: "updater", code: "check_failed", detail: diagnosticErrorDetail(error))
            checkMessage = "Couldn’t check for updates."
            // Update checks must never interrupt normal app startup.
        }
    }

    /// Stable asks GitHub for `releases/latest`, which excludes prereleases and drafts by
    /// definition. Beta has no equivalent endpoint, so it lists recent releases and picks the
    /// highest version among them - prereleases included. Picking by version rather than list
    /// order matters for graduation: once `2.5.0` ships, someone on `2.5.0-beta.2` must be
    /// offered the stable build even if a stray older beta was published after it.
    private func fetchCandidateRelease(channel: UpdateChannel, generation: Int) async throws -> GitHubRelease? {
        if channel == .stable {
            guard let data = try await fetch(latestReleaseURL, generation: generation, channel: channel) else { return nil }
            return try JSONDecoder().decode(GitHubRelease.self, from: data)
        }
        guard let data = try await fetch(releaseListURL, generation: generation, channel: channel) else { return nil }
        let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        return releases
            .filter { !$0.draft }
            .max { Self.compareVersions(Self.normalizedVersion($0.tagName), Self.normalizedVersion($1.tagName)) == .orderedAscending }
    }

    /// Returns nil when the response was handled as a status message (rate limit, HTTP error).
    private func fetch(_ url: URL, generation: Int, channel: UpdateChannel) async throws -> Data? {
        var request = URLRequest(url: url)
        request.setValue(appUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10

        let (data, response) = try await session.data(for: request)
        guard generation == channelGeneration, channel == self.channel else { return nil }
        guard let http = response as? HTTPURLResponse else {
            checkMessage = "Couldn't check for updates."
            return nil
        }
        if http.statusCode == 429 {
            checkMessage = nil
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            checkMessage = "Couldn't check for updates."
            return nil
        }
        return data
    }

    /// Native CPU architecture of the Mac, even when an x86_64 binary is running under Rosetta 2.
    /// `hw.optional.arm64` reports 1 on Apple Silicon regardless of translation, so a direct-
    /// download install running under Rosetta self-heals to native arm64 on its next update.
    nonisolated static var preferredArchitecture: HostArchitecture {
        var isARM64: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.optional.arm64", &isARM64, &size, nil, 0) == 0, isARM64 == 1 {
            return .arm64
        }
        #if arch(arm64)
        return .arm64
        #else
        return .x86_64
        #endif
    }

    /// Picks the best macOS DMG for this Mac from a release's asset list.
    ///
    /// Priority:
    /// 1. Architecture-specific DMG (`Toki_<base>_<arch>.dmg`, or any `_<arch>.dmg`).
    /// 2. Universal DMG (`Toki_<base>_all.dmg`, `Toki_<base>.dmg`, or legacy `_universal.dmg`).
    /// 3. Any other `.dmg` that does not explicitly name the opposite architecture.
    ///
    /// Never selects an opposite-architecture DMG, and ignores non-DMG release files.
    nonisolated static func selectDMGAsset(
        from assets: [GitHubRelease.Asset],
        releaseVersion: String,
        preferredArch: HostArchitecture = preferredArchitecture
    ) -> GitHubRelease.Asset? {
        let dmgAssets = assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        guard !dmgAssets.isEmpty else { return nil }

        let base = baseVersion(from: normalizedVersion(releaseVersion)).lowercased()
        let archSuffix = "_\(preferredArch.rawValue).dmg"
        let oppositeSuffix = preferredArch == .arm64 ? "_x86_64.dmg" : "_arm64.dmg"

        if !base.isEmpty {
            let exactArchName = "toki_\(base)\(archSuffix)"
            if let exact = dmgAssets.first(where: { $0.name.lowercased() == exactArchName }) {
                return exact
            }
        }
        if let archMatch = dmgAssets.first(where: { $0.name.lowercased().hasSuffix(archSuffix) }) {
            return archMatch
        }
        if !base.isEmpty {
            for candidate in ["toki_\(base)_all.dmg", "toki_\(base).dmg", "toki_\(base)_universal.dmg"] {
                if let match = dmgAssets.first(where: { $0.name.lowercased() == candidate }) {
                    return match
                }
            }
        }
        if let universal = dmgAssets.first(where: {
            let lower = $0.name.lowercased()
            return lower.hasSuffix("_all.dmg") || lower.hasSuffix("_universal.dmg")
        }) {
            return universal
        }
        return dmgAssets.first { !$0.name.lowercased().hasSuffix(oppositeSuffix) }
    }

    nonisolated static func baseVersion(from version: String) -> String {
        version
            .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? version
    }

    nonisolated static func whyUpdateLine(fromNotes notes: String) -> String? {
        let prefix = "one line:"
        for rawLine in notes.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.lowercased().hasPrefix(prefix) else { continue }
            let value = line.dropFirst(prefix.count)
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "`", with: "")
                .trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : String(value.prefix(160))
        }
        return nil
    }

    nonisolated static func normalizedVersion(_ value: String) -> String {
        var version = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if version.lowercased().hasPrefix("v") {
            version.removeFirst()
        }
        return version
    }

    nonisolated static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        compareVersions(candidate, normalizedVersion(current)) == .orderedDescending
    }

    /// Semver-aware ordering, which the previous `String.compare(options: .numeric)` was not:
    /// that ordering ranks `2.5.0-beta.1` above `2.5.0` because the prerelease tag makes the
    /// string longer. Getting this right is what lets a beta build graduate - `2.5.0` must beat
    /// `2.5.0-beta.2` so the stable release is offered to beta testers, and must NOT beat itself
    /// so stable users aren't reinstalled in a loop.
    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = parseVersion(lhs)
        let right = parseVersion(rhs)

        for index in 0..<max(left.core.count, right.core.count) {
            let a = index < left.core.count ? left.core[index] : 0
            let b = index < right.core.count ? right.core[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }

        // Same core version: a full release outranks any of its prereleases.
        switch (left.prerelease.isEmpty, right.prerelease.isEmpty) {
        case (true, true): return .orderedSame
        case (true, false): return .orderedDescending
        case (false, true): return .orderedAscending
        case (false, false): break
        }

        for index in 0..<max(left.prerelease.count, right.prerelease.count) {
            // Fewer identifiers sorts first (semver: `-beta` < `-beta.1`).
            guard index < left.prerelease.count else { return .orderedAscending }
            guard index < right.prerelease.count else { return .orderedDescending }
            let a = left.prerelease[index]
            let b = right.prerelease[index]
            switch (Int(a), Int(b)) {
            case let (numA?, numB?):
                if numA != numB { return numA < numB ? .orderedAscending : .orderedDescending }
            case (.some, nil):
                // Numeric identifiers sort below alphanumeric ones (semver spec rule 11).
                return .orderedAscending
            case (nil, .some):
                return .orderedDescending
            case (nil, nil):
                if a != b { return a < b ? .orderedAscending : .orderedDescending }
            }
        }
        return .orderedSame
    }

    private nonisolated static func parseVersion(_ value: String) -> (core: [Int], prerelease: [String]) {
        // Build metadata (`+sha`) never affects precedence, so it is stripped outright.
        let withoutBuild = value.split(separator: "+", maxSplits: 1).first ?? ""
        let parts = withoutBuild.split(separator: "-", maxSplits: 1)
        let core = (parts.first ?? "").split(separator: ".").map { Int($0) ?? 0 }
        let prerelease = parts.count > 1 ? parts[1].split(separator: ".").map(String.init) : []
        return (core, prerelease)
    }
}

private let dismissedVersionKey = "dismissedUpdateVersion"
private let snoozedVersionKey = "snoozedUpdateVersion"
private let snoozedUntilKey = "snoozedUpdateUntil"
private let lastUpdateCheckKey = "lastUpdateCheckAt"
private let updateChannelKey = "updateChannel"
private let automaticUpdatesEnabledKey = "automaticUpdatesEnabled"
private let attemptedUpdateVersionKey = "attemptedUpdateVersion"
private let pendingUpdateFromVersionKey = "pendingUpdateFromVersion"
private let pendingUpdateTargetVersionKey = "pendingUpdateTargetVersion"
private let pendingUpdateOperationIDKey = "pendingUpdateOperationID"
private let completedUpdateVersionKey = "completedUpdateVersion"
private let completedNotificationVersionKey = "completedUpdateNotificationVersion"
private let updateCheckInterval: TimeInterval = 5 * 60
