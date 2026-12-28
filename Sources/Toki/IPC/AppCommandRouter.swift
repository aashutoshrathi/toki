import AppKit
import Foundation

@MainActor
protocol AppUIControlling: AnyObject {
    var navigation: MenuNavigation { get }
    var isPopoverShown: Bool { get }
    func openDestination(_ destination: MenuDestination) async -> (opened: Bool, destination: String, errorCode: String?, errorMessage: String?)
    func togglePopoverFromCLI() async -> Bool
    func closePopoverFromCLI() -> Bool
    func highlightStatusItemFromCLI() -> Bool
    func quitAppFromCLI()
}

@MainActor
final class AppCommandRouter {
    private let store: UsageStore
    private let updateChecker: UpdateChecker
    private let remoteServer: RemoteControlServer
    private weak var uiController: (any AppUIControlling)?
    private let operationsURL: URL
    private var mutationCache = IPCMutationCache(capacity: 128)
    private var inFlightMutations: Set<String> = []

    init(
        store: UsageStore,
        updateChecker: UpdateChecker,
        remoteServer: RemoteControlServer = .shared,
        uiController: (any AppUIControlling)?,
        operationsURL: URL
    ) {
        self.store = store
        self.updateChecker = updateChecker
        self.remoteServer = remoteServer
        self.uiController = uiController
        self.operationsURL = operationsURL
    }

    func handleRawFrame(_ data: Data) async -> Data {
        let request: IPCRequest
        do {
            request = try JSONDecoder().decode(IPCRequest.self, from: data)
        } catch {
            let err = IPCResponse.failure(
                requestID: "unknown",
                code: "invalid_request",
                message: "Malformed IPC JSON request.",
                exitCode: Int(CLIExitCode.invalidArguments.rawValue)
            )
            return (try? JSONEncoder().encode(err)) ?? Data()
        }
        let response = await handle(request)
        return (try? JSONEncoder().encode(response)) ?? Data()
    }

    func handle(_ request: IPCRequest) async -> IPCResponse {
        guard request.protocolVersion == IPCProtocol.currentMajorVersion else {
            return .failure(
                requestID: request.requestID,
                code: "protocol_mismatch",
                message: "Unsupported IPC protocol version \(request.protocolVersion); running Toki supports version \(IPCProtocol.currentMajorVersion).",
                exitCode: Int(CLIExitCode.unavailable.rawValue)
            )
        }

        let isMutation = Self.mutatingMethods.contains(request.method)
        if isMutation {
            if let cached = mutationCache.cachedResponse(for: request.requestID) {
                return cached
            }
            if inFlightMutations.contains(request.requestID) {
                return .failure(
                    requestID: request.requestID,
                    code: "busy",
                    message: "Mutation request `\(request.requestID)` is already in flight.",
                    exitCode: Int(CLIExitCode.preconditionFailed.rawValue)
                )
            }
            inFlightMutations.insert(request.requestID)
        }
        defer {
            if isMutation {
                inFlightMutations.remove(request.requestID)
            }
        }

        let response = await dispatch(request)
        if isMutation {
            mutationCache.store(response, for: request.requestID)
        }
        return response
    }

    private static let mutatingMethods: Set<String> = [
        "resets.redeem", "resets.rules.set",
        "agents.open", "agents.terminate",
        "remote.start", "remote.stop", "remote.restart", "remote.config.set",
        "remote.tailscale.enable_serve", "remote.devices.revoke",
        "ui.open", "ui.toggle", "ui.close", "ui.highlight", "ui.quit",
        "sessions.start", "sessions.stop",
        "events.clear",
        "accounts.rename", "accounts.adjust", "accounts.reset_tracking", "accounts.switch",
        "config.set", "config.unset", "config.apply", "config.reload",
        "prefs.set",
        "update.channel.set", "update.automatic.set", "update.install"
    ]

    private func dispatch(_ request: IPCRequest) async -> IPCResponse {
        let id = request.requestID
        let p = request.params

        switch request.method {
        case "handshake":
            return .success(requestID: id, data: .object([
                "protocol_version": .int(IPCProtocol.currentMajorVersion),
                "schema_version": .int(IPCProtocol.schemaVersion),
                "app_version": .string(UpdateChecker.installedVersion),
                "marketing_version": .string(appVersion),
                "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)),
                "capabilities": .array(IPCProtocol.supportedCapabilities.map { .string($0) }),
                "config_path": .string(URL(fileURLWithPath: ConfigLoader.path).standardizedFileURL.path),
                "state_path": .string(URL(fileURLWithPath: StateLoader.path).standardizedFileURL.path)
            ]))

        case "status":
            let readySnapshots = store.snapshots.filter { !$0.isLoadingPlaceholder }
            let accountRows = readySnapshots.map {
                CLISerializers.accountSnapshotJSON($0, observedAt: store.lastUpdated, freshness: "cached")
            }
            let waitingCount = store.activeAgents.filter(\.needsInput).count
            return .success(requestID: id, data: .object([
                "app_running": .bool(true),
                "app_version": .string(UpdateChecker.installedVersion),
                "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)),
                "network_available": .bool(store.isNetworkAvailable),
                "needs_onboarding": .bool(store.needsOnboarding),
                "last_updated_at": store.lastUpdated.map { .string(CLIDateFormatter.iso8601UTC($0)) } ?? .null,
                "active_agents_count": .int(store.activeAgents.count),
                "agents_awaiting_input": .int(waitingCount),
                "remote_control": remoteStatusJSON(),
                "accounts": .array(accountRows)
            ]))

        case "providers.list":
            return .success(requestID: id, data: .object([
                "providers": .array(CLIProviderSlug.allProviders.map(CLISerializers.providerJSON))
            ]))

        case "accounts.list":
            let providerFilter = p["provider"]?.stringValue.flatMap(CLIProviderSlug.parse)
            if let raw = p["provider"]?.stringValue, providerFilter == nil {
                return .failure(requestID: id, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            let rows = store.snapshots
                .filter { !$0.isLoadingPlaceholder }
                .filter { providerFilter == nil || $0.provider == providerFilter }
                .map { snapshot -> JSONValue in
                    .object([
                        "id": .string(snapshot.id),
                        "name": .string(snapshot.name),
                        "provider": .string(CLIProviderSlug.slug(for: snapshot.provider)),
                        "provider_display_name": .string(snapshot.provider.displayName),
                        "primary": .string(snapshot.primary),
                        "is_error": .bool(snapshot.isError),
                        "can_adjust": .bool(snapshot.canAdjust),
                        "can_switch": .bool(snapshot.switchTarget != nil),
                        "supports_resets": .bool(snapshot.provider == .codex || snapshot.provider == .claudeCode)
                    ])
                }
            return .success(requestID: id, data: .object(["accounts": .array(rows)]))

        case "accounts.rename":
            guard let accountID = p["id"]?.stringValue, let label = p["label"]?.stringValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Missing account id or --label.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            guard let snapshot = store.snapshots.first(where: { $0.id == accountID }) else {
                return .failure(requestID: id, code: "account_not_found", message: "No account found with id `\(accountID)`.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object([
                    "dry_run": .bool(true),
                    "id": .string(snapshot.id),
                    "current_label": .string(snapshot.name),
                    "new_label": .string(label)
                ]))
            }
            store.renameAccount(snapshot: snapshot, alias: label)
            if let err = store.configError {
                return .failure(requestID: id, code: "write_failed", message: err, exitCode: Int(CLIExitCode.operationFailed.rawValue))
            }
            return .success(requestID: id, data: .object([
                "id": .string(snapshot.id),
                "label": .string(label)
            ]))

        case "accounts.adjust":
            guard let accountID = p["id"]?.stringValue, let delta = p["by"]?.doubleValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Missing account id or numeric --by value.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            guard let account = store.config?.accounts.first(where: { $0.id == accountID }) else {
                return .failure(requestID: id, code: "account_not_found", message: "No configured account with id `\(accountID)`.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            guard account.provider.isConsumerTracked else {
                return .failure(requestID: id, code: "unsupported_provider_capability", message: "Account `\(accountID)` is not manually tracked.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object(["dry_run": .bool(true), "id": .string(accountID), "delta": .double(delta)]))
            }
            store.adjustUsage(accountID: accountID, delta: delta)
            return .success(requestID: id, data: .object(["id": .string(accountID), "delta": .double(delta)]))

        case "accounts.reset_tracking":
            guard let accountID = p["id"]?.stringValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Missing account id.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            guard let account = store.config?.accounts.first(where: { $0.id == accountID }) else {
                return .failure(requestID: id, code: "account_not_found", message: "No configured account with id `\(accountID)`.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            guard account.provider.isConsumerTracked else {
                return .failure(requestID: id, code: "unsupported_provider_capability", message: "Account `\(accountID)` is not manually tracked.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object(["dry_run": .bool(true), "id": .string(accountID)]))
            }
            store.resetUsage(accountID: accountID)
            return .success(requestID: id, data: .object(["id": .string(accountID), "reset": .bool(true)]))

        case "accounts.switch":
            guard let accountID = p["id"]?.stringValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Missing account id.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            guard let snapshot = store.snapshots.first(where: { $0.id == accountID }) else {
                return .failure(requestID: id, code: "account_not_found", message: "No account found with id `\(accountID)`.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            guard let target = snapshot.switchTarget else {
                return .failure(requestID: id, code: "unsupported_provider_capability", message: "Account `\(accountID)` does not have a configured switch target.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object(["dry_run": .bool(true), "id": .string(accountID), "target": .string(target)]))
            }
            store.switchClaudeAccount(target: target, command: snapshot.switchCommand)
            return .success(requestID: id, data: .object(["id": .string(accountID), "target": .string(target)]), status: .accepted)

        case "usage.get":
            return await handleUsage(requestID: id, params: p)

        case "usage.daily":
            return await handleUsageDaily(requestID: id, params: p)

        case "usage.history":
            return handleUsageHistory(requestID: id, params: p)

        case "usage.spend":
            return await handleUsageSpend(requestID: id, params: p)

        case "resets.list":
            return await handleResetsList(requestID: id, params: p)

        case "resets.redeem":
            return await handleResetsRedeem(requestID: id, params: p)

        case "resets.rules.get":
            return .success(requestID: id, data: CLISerializers.autoResetRulesJSON(store.preferences))

        case "resets.rules.set":
            let result = CLIPrefsHelper.applyAutoResetRules(
                enabledRaw: p["enabled"]?.stringValue,
                weeklyLeftRaw: p["weekly_left"]?.stringValue,
                weeklyMinHoursRaw: p["weekly_min_hours"]?.stringValue,
                expiryMinutesRaw: p["expiry_within_minutes"]?.stringValue,
                to: store.preferences
            )
            switch result {
            case .failure(let err):
                return .failure(requestID: id, code: err.code, message: err.message, exitCode: Int(err.exitCode.rawValue))
            case .success(let (next, expands)):
                if p["dry_run"]?.boolValue == true {
                    return .success(requestID: id, data: .object([
                        "dry_run": .bool(true),
                        "expands_redemption": .bool(expands),
                        "rules": CLISerializers.autoResetRulesJSON(next)
                    ]))
                }
                if expands && p["confirmed"]?.boolValue != true {
                    return .failure(
                        requestID: id,
                        code: "confirmation_required",
                        message: "Broadening or enabling auto-reset rules requires confirmation (--yes).",
                        exitCode: Int(CLIExitCode.permissionOrConfirmation.rawValue)
                    )
                }
                do {
                    try store.updatePreferencesThrowing(next)
                    return .success(requestID: id, data: CLISerializers.autoResetRulesJSON(store.preferences))
                } catch {
                    return .failure(requestID: id, code: "write_failed", message: error.localizedDescription, exitCode: Int(CLIExitCode.operationFailed.rawValue))
                }
            }

        case "agents.list", "agents.attention":
            let onlyAttention = request.method == "agents.attention"
            let providerFilter = p["provider"]?.stringValue.flatMap(CLIProviderSlug.parse)
            if let raw = p["provider"]?.stringValue, providerFilter == nil {
                return .failure(requestID: id, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            if p["refresh"]?.boolValue == true {
                let scanned = await ActiveAgentScanner.scan()
                store.activeAgents = scanned
                // The tracker, not the published array, is what knows whether a waiting
                // episode has been announced, so a CLI-triggered scan has to feed it too.
                // Otherwise the next timer scan compares against a set that skipped this
                // scan and either repeats an announcement or misses the next episode.
                store.notifyNewlyWaitingAgents(in: scanned)
            }
            let agents = store.activeAgents
                .filter { providerFilter == nil || $0.provider == providerFilter }
                .filter { !onlyAttention || $0.needsInput }
            return .success(requestID: id, data: .object([
                "agents": .array(agents.map(CLISerializers.activeAgentJSON)),
                "count": .int(agents.count)
            ]))

        case "agents.open":
            guard let agentID = p["id"]?.intValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Agent ID must be an integer.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            guard let agent = store.activeAgents.first(where: { Int($0.id) == agentID }) else {
                return .failure(requestID: id, code: "agent_not_found", message: "No active agent with id `\(agentID)`.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            ActiveAgentNavigator.navigate(to: agent)
            return .success(requestID: id, data: .object([
                "id": .int(agentID),
                "outcome": .string(agent.hasTerminalTarget ? "focused" : "host_activated")
            ]))

        case "agents.terminate":
            guard let agentID = p["id"]?.intValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Agent ID must be an integer.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            guard let agent = store.activeAgents.first(where: { Int($0.id) == agentID }) else {
                return .failure(requestID: id, code: "agent_not_found", message: "No active agent with id `\(agentID)`.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object([
                    "dry_run": .bool(true),
                    "agent": CLISerializers.activeAgentJSON(agent),
                    "can_terminate": .bool(agent.canTerminate)
                ]))
            }
            let outcome = ActiveAgentTerminator.terminate(agent)
            switch outcome {
            case .signalSent:
                store.activeAgents.removeAll { $0.id == agent.id }
                return .success(requestID: id, data: .object([
                    "id": .int(agentID),
                    "outcome": .string(outcome.rawValue)
                ]))
            case .notAProcess:
                return .failure(requestID: id, code: "unsupported_provider_capability", message: "Agent `\(agentID)` is an editor thread without a standalone process.", exitCode: Int(CLIExitCode.notFound.rawValue))
            case .staleTarget:
                return .failure(requestID: id, code: "stale_target", message: "Agent `\(agentID)` is no longer running or its PID changed.", exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
            case .signalFailed:
                return .failure(requestID: id, code: "operation_failed", message: "Failed to send SIGTERM to agent `\(agentID)`.", exitCode: Int(CLIExitCode.operationFailed.rawValue))
            }

        case "remote.status":
            return .success(requestID: id, data: remoteStatusJSON())

        case "remote.start":
            let ready = await remoteServer.startAndWait(timeout: 8)
            guard ready else {
                if let err = remoteServer.lastError {
                    let code = err.lowercased().contains("in use") ? "port_in_use" : "operation_failed"
                    return .failure(requestID: id, code: code, message: err, exitCode: Int(CLIExitCode.operationFailed.rawValue))
                }
                return .failure(requestID: id, code: "timeout", message: "Remote Control did not finish starting before the readiness deadline.", exitCode: Int(CLIExitCode.timeoutOrUnknown.rawValue))
            }
            return .success(requestID: id, data: remoteStatusJSON())

        case "remote.stop":
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object(["dry_run": .bool(true), "running": .bool(remoteServer.isRunning)]))
            }
            _ = await remoteServer.stopAndWait(timeout: 5)
            return .success(requestID: id, data: remoteStatusJSON())

        case "remote.restart":
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object(["dry_run": .bool(true), "running": .bool(remoteServer.isRunning)]))
            }
            let ready = await remoteServer.restartAndWait(timeout: 10)
            guard ready else {
                if let err = remoteServer.lastError {
                    let code = err.lowercased().contains("in use") ? "port_in_use" : "operation_failed"
                    return .failure(requestID: id, code: code, message: err, exitCode: Int(CLIExitCode.operationFailed.rawValue))
                }
                return .failure(requestID: id, code: "timeout", message: "Remote Control did not finish restarting before the readiness deadline.", exitCode: Int(CLIExitCode.timeoutOrUnknown.rawValue))
            }
            return .success(requestID: id, data: remoteStatusJSON())

        case "remote.config.get":
            return .success(requestID: id, data: remoteConfigJSON())

        case "remote.config.set":
            return await handleRemoteConfigSet(requestID: id, params: p)

        case "remote.tailscale.status":
            await remoteServer.refreshTailscaleStatus().value
            return .success(requestID: id, data: tailscaleStatusJSON())

        case "remote.tailscale.enable_serve":
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object([
                    "dry_run": .bool(true),
                    "tailscale_https_port": .int(remoteServer.tailscaleHTTPSPort),
                    "serve_ready": remoteServer.tailscaleServeReady.map { .bool($0) } ?? .null
                ]))
            }
            remoteServer.enableTailscaleServe()
            let deadline = Date().addingTimeInterval(8)
            while remoteServer.isEnablingServe && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if let failure = remoteServer.serveSetupFailure {
                return .failure(requestID: id, code: "operation_failed", message: failure.message, exitCode: Int(CLIExitCode.operationFailed.rawValue))
            }
            if remoteServer.isEnablingServe {
                return .failure(requestID: id, code: "timeout", message: "Enabling Tailscale Serve did not finish before the deadline.", exitCode: Int(CLIExitCode.timeoutOrUnknown.rawValue))
            }
            return .success(requestID: id, data: tailscaleStatusJSON())

        case "remote.url":
            guard remoteServer.isRunning else {
                return .failure(requestID: id, code: "precondition_failed", message: "Remote Control is not running.", exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
            }
            let reveal = p["show_secret"]?.boolValue ?? false
            let url = reveal ? remoteServer.connectURL : CLISerializers.redactedURL(remoteServer.connectURL)
            return .success(requestID: id, data: .object([
                "url": url.map { .string($0) } ?? .null,
                "redacted": .bool(!reveal),
                "host_mode": .string(remoteHostSlug(remoteServer.hostMode)),
                "companion_mode": .string(remoteCompanionSlug(remoteServer.companionAppMode))
            ]))

        case "remote.pairing_code":
            guard p["show_secret"]?.boolValue == true else {
                return .failure(requestID: id, code: "confirmation_required", message: "Pass `--show-secret` to display the current pairing code.", exitCode: Int(CLIExitCode.permissionOrConfirmation.rawValue))
            }
            guard remoteServer.isRunning, let code = remoteServer.pairingCode else {
                return .failure(requestID: id, code: "precondition_failed", message: "Remote Control is not running or pairing code is not ready yet.", exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
            }
            return .success(requestID: id, data: .object([
                "pairing_code": .string(code),
                "expires_at": remoteServer.pairingCodeExpiresAt.map { .string(CLIDateFormatter.iso8601UTC($0)) } ?? .null
            ]))

        case "remote.devices.list":
            let showSensitive = p["show_sensitive"]?.boolValue ?? false
            let devices = remoteServer.pairedDevices.map { d -> JSONValue in
                .object([
                    "id": .string(d.id),
                    "name": .string(showSensitive ? d.name : "<redacted>"),
                    "ip": .string(showSensitive ? d.ip : "<redacted>"),
                    "proxied": .bool(d.proxied),
                    "paired_at": .string(CLIDateFormatter.iso8601UTC(d.paired)),
                    "last_seen_at": .string(CLIDateFormatter.iso8601UTC(d.seen)),
                    "expires_at": .string(CLIDateFormatter.iso8601UTC(d.expires))
                ])
            }
            return .success(requestID: id, data: .object([
                "running": .bool(remoteServer.isRunning),
                "devices": .array(devices)
            ]))

        case "remote.devices.revoke":
            guard let deviceID = p["id"]?.stringValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Missing device ID.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            guard remoteServer.isRunning else {
                return .failure(requestID: id, code: "precondition_failed", message: "Remote Control is not running.", exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
            }
            if p["dry_run"]?.boolValue == true {
                let exists = remoteServer.pairedDevices.contains { $0.id == deviceID }
                return .success(requestID: id, data: .object(["dry_run": .bool(true), "id": .string(deviceID), "present": .bool(exists)]))
            }
            guard let revoked = await remoteServer.revokeDeviceAndWait(id: deviceID, timeout: 5) else {
                return .failure(requestID: id, code: "precondition_failed", message: "Remote Control is not running.", exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
            }
            guard revoked else {
                return .failure(requestID: id, code: "device_not_found", message: "Paired device `\(deviceID)` was not found or could not be revoked.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            return .success(requestID: id, data: .object(["id": .string(deviceID), "revoked": .bool(true)]))

        case "ui.open":
            guard let ui = uiController else {
                return .failure(requestID: id, code: "gui_session_unavailable", message: "Toki GUI controller is unavailable.", exitCode: Int(CLIExitCode.unavailable.rawValue))
            }
            let destRaw = p["destination"]?.stringValue
            let sectionRaw = p["section"]?.stringValue
            let destination: MenuDestination
            if let destRaw {
                switch destRaw.lowercased() {
                case "accounts": destination = .tab(.accounts)
                case "agents": destination = .tab(.agents)
                case "analytics": destination = .tab(.analytics)
                case "events": destination = .tab(.events)
                case "settings":
                    let section = sectionRaw.flatMap { SettingsFocusSection(rawValue: $0.lowercased()) }
                    if let sectionRaw, section == nil {
                        return .failure(requestID: id, code: "invalid_arguments", message: "Unknown settings section `\(sectionRaw)`. Use `remote`, `resets`, or `updates`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
                    }
                    destination = .settings(section)
                case "changelog": destination = .changelog
                case "setup": destination = .setup
                default:
                    return .failure(requestID: id, code: "invalid_arguments", message: "Unknown destination `\(destRaw)`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
                }
            } else {
                destination = .tab(ui.navigation.selectedTab)
            }
            let outcome = await ui.openDestination(destination)
            if let code = outcome.errorCode {
                return .failure(requestID: id, code: code, message: outcome.errorMessage ?? "Cannot open destination.", exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
            }
            return .success(requestID: id, data: .object([
                "opened": .bool(outcome.opened),
                "destination": .string(outcome.destination)
            ]))

        case "ui.toggle":
            guard let ui = uiController else {
                return .failure(requestID: id, code: "gui_session_unavailable", message: "Toki GUI controller is unavailable.", exitCode: Int(CLIExitCode.unavailable.rawValue))
            }
            let shown = await ui.togglePopoverFromCLI()
            return .success(requestID: id, data: .object(["shown": .bool(shown)]))

        case "ui.close":
            guard let ui = uiController else {
                return .success(requestID: id, data: .object(["closed": .bool(true)]))
            }
            let closed = ui.closePopoverFromCLI()
            return .success(requestID: id, data: .object(["closed": .bool(closed)]))

        case "ui.highlight":
            guard let ui = uiController else {
                return .failure(requestID: id, code: "gui_session_unavailable", message: "Toki GUI controller is unavailable.", exitCode: Int(CLIExitCode.unavailable.rawValue))
            }
            let highlighted = ui.highlightStatusItemFromCLI()
            return .success(requestID: id, data: .object(["highlighted": .bool(highlighted)]))

        case "ui.quit":
            uiController?.quitAppFromCLI()
            return .success(requestID: id, data: .object(["quitting": .bool(true)]), status: .accepted)

        case "sessions.status":
            if let session = store.session {
                let burn = store.sessionBurnLines().map {
                    JSONValue.object(["account": .string($0.label), "burn": .string($0.value)])
                }
                return .success(requestID: id, data: .object([
                    "active": .bool(true),
                    "started_at": .string(CLIDateFormatter.iso8601UTC(session.startedAt)),
                    "elapsed_seconds": .int(Int(Date().timeIntervalSince(session.startedAt))),
                    "burn": .array(burn)
                ]))
            }
            return .success(requestID: id, data: .object(["active": .bool(false)]))

        case "sessions.start":
            let alreadyActive = store.session != nil
            if !alreadyActive {
                store.startSession()
            }
            let startedAt = store.session?.startedAt ?? Date()
            return .success(requestID: id, data: .object([
                "active": .bool(true),
                "already_active": .bool(alreadyActive),
                "started_at": .string(CLIDateFormatter.iso8601UTC(startedAt))
            ]))

        case "sessions.stop":
            guard let session = store.session else {
                return .success(requestID: id, data: .object(["active": .bool(false), "was_active": .bool(false)]))
            }
            let burn = store.sessionBurnLines().map {
                JSONValue.object(["account": .string($0.label), "burn": .string($0.value)])
            }
            let elapsed = Int(Date().timeIntervalSince(session.startedAt))
            store.endSession()
            return .success(requestID: id, data: .object([
                "active": .bool(false),
                "was_active": .bool(true),
                "elapsed_seconds": .int(elapsed),
                "burn": .array(burn)
            ]))

        case "events.list":
            return handleEventsList(requestID: id, params: p)

        case "events.clear":
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object(["dry_run": .bool(true), "count": .int(store.events.count)]))
            }
            let cleared = store.events.count
            store.clearEvents()
            return .success(requestID: id, data: .object(["cleared": .int(cleared)]))

        case "service.status":
            return await handleServiceStatus(requestID: id, params: p)

        case "config.show", "config.get", "config.set", "config.unset", "config.apply":
            return handleConfigMethod(request.method, requestID: id, params: p)

        case "config.reload":
            store.reloadConfig()
            return .success(requestID: id, data: .object([
                "reloaded": .bool(true),
                "config_error": store.configError.map { .string($0) } ?? .null
            ]))

        case "prefs.list":
            return .success(requestID: id, data: CLISerializers.preferencesJSON(store.preferences))

        case "prefs.get":
            guard let key = p["key"]?.stringValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Missing preference key.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            switch CLIPrefsHelper.get(key: key, from: store.preferences) {
            case .failure(let err):
                return .failure(requestID: id, code: err.code, message: err.message, exitCode: Int(err.exitCode.rawValue))
            case .success(let val):
                return .success(requestID: id, data: .object(["key": .string(key), "value": val]))
            }

        case "prefs.set":
            guard let key = p["key"]?.stringValue, let val = p["value"]?.stringValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Missing preference key or value.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            switch CLIPrefsHelper.apply(key: key, rawValue: val, to: store.preferences) {
            case .failure(let err):
                return .failure(requestID: id, code: err.code, message: err.message, exitCode: Int(err.exitCode.rawValue))
            case .success(let next):
                if p["dry_run"]?.boolValue == true {
                    let rendered = (try? CLIPrefsHelper.get(key: key, from: next).get()) ?? .null
                    return .success(requestID: id, data: .object(["dry_run": .bool(true), "key": .string(key), "value": rendered]))
                }
                do {
                    try store.updatePreferencesThrowing(next)
                    let rendered = (try? CLIPrefsHelper.get(key: key, from: store.preferences).get()) ?? .null
                    return .success(requestID: id, data: .object(["key": .string(key), "value": rendered]))
                } catch {
                    return .failure(requestID: id, code: "write_failed", message: error.localizedDescription, exitCode: Int(CLIExitCode.operationFailed.rawValue))
                }
            }

        case "update.status":
            return .success(requestID: id, data: updateStatusJSON())

        case "update.check":
            let requestedChannel: UpdateChannel
            if let rawChannel = p["channel"]?.stringValue {
                guard let parsed = UpdateChannel(rawValue: rawChannel.lowercased()) else {
                    return .failure(requestID: id, code: "invalid_arguments", message: "Channel must be `stable` or `beta`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
                }
                requestedChannel = parsed
            } else {
                requestedChannel = updateChecker.channel
            }
            do {
                let result = try await ReleaseLookup.check(channel: requestedChannel)
                return .success(requestID: id, data: observationalUpdateJSON(result))
            } catch {
                return .failure(requestID: id, code: "provider_unavailable", message: error.localizedDescription, exitCode: Int(CLIExitCode.operationFailed.rawValue))
            }

        case "update.channel.get":
            return .success(requestID: id, data: .object([
                "channel": .string(updateChecker.channel.rawValue),
                "brew_managed": .bool(updateChecker.isBrewManaged),
                "brew_cask": updateChecker.installedCaskName.map { .string($0) } ?? .null
            ]))

        case "update.channel.set":
            guard let raw = p["channel"]?.stringValue, let target = UpdateChannel(rawValue: raw.lowercased()) else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Channel must be `stable` or `beta`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object([
                    "dry_run": .bool(true),
                    "current_channel": .string(updateChecker.channel.rawValue),
                    "target_channel": .string(target.rawValue),
                    "brew_managed": .bool(updateChecker.isBrewManaged),
                    "current_cask": updateChecker.installedCaskName.map { .string($0) } ?? .null,
                    "target_cask": updateChecker.isBrewManaged ? .string(BrewCask.cask(for: target)) : .null
                ]))
            }
            switch updateChecker.setChannelFromCLI(target, operationsURL: operationsURL) {
            case .failure(let err):
                return .failure(requestID: id, code: err.code, message: err.message, exitCode: Int(err.exitCode.rawValue))
            case .success(let opRecord):
                if let opRecord {
                    return .success(requestID: id, data: updateOperationJSON(opRecord), status: .accepted)
                }
                return .success(requestID: id, data: .object([
                    "channel": .string(updateChecker.channel.rawValue),
                    "brew_managed": .bool(updateChecker.isBrewManaged)
                ]))
            }

        case "update.automatic.get":
            return .success(requestID: id, data: .object([
                "automatic_updates": .bool(updateChecker.automaticUpdatesEnabled),
                "channel": .string(updateChecker.channel.rawValue)
            ]))

        case "update.automatic.set":
            guard let enabled = p["enabled"]?.boolValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Expected on|off.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            if p["dry_run"]?.boolValue == true {
                return .success(requestID: id, data: .object(["dry_run": .bool(true), "automatic_updates": .bool(enabled)]))
            }
            updateChecker.setAutomaticUpdatesEnabled(enabled)
            return .success(requestID: id, data: .object(["automatic_updates": .bool(updateChecker.automaticUpdatesEnabled)]))

        case "update.install":
            let expectedVersion = p["version"]?.stringValue
            if p["dry_run"]?.boolValue == true {
                do {
                    let check = try await ReleaseLookup.check(channel: updateChecker.channel)
                    return .success(requestID: id, data: .object([
                        "dry_run": .bool(true),
                        "installed_version": .string(check.installedVersion),
                        "update_available": .bool(check.updateAvailable),
                        "target_version": check.availableUpdate.map { .string($0.version) } ?? .null,
                        "brew_managed": .bool(updateChecker.isBrewManaged),
                        "message": .string(check.message)
                    ]))
                } catch {
                    return .failure(requestID: id, code: "provider_unavailable", message: error.localizedDescription, exitCode: Int(CLIExitCode.operationFailed.rawValue))
                }
            }
            switch await updateChecker.startInstallFromCLI(expectedVersion: expectedVersion, operationsURL: operationsURL) {
            case .failure(let err):
                if err.code == "up_to_date" {
                    return .success(requestID: id, data: .object([
                        "status": .string("up_to_date"),
                        "message": .string(err.message),
                        "installed_version": .string(UpdateChecker.installedVersion)
                    ]))
                }
                return .failure(requestID: id, code: err.code, message: err.message, exitCode: Int(err.exitCode.rawValue))
            case .success(let record):
                return .success(requestID: id, data: updateOperationJSON(record), status: .accepted)
            }

        case "update.operation":
            guard let opID = p["id"]?.stringValue else {
                return .failure(requestID: id, code: "invalid_arguments", message: "Missing operation ID.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            updateChecker.reconcileUpdateOperations(at: operationsURL)
            guard let record = UpdateOperationStore.record(id: opID, at: operationsURL) else {
                return .failure(requestID: id, code: "not_found", message: "Update operation `\(opID)` not found.", exitCode: Int(CLIExitCode.notFound.rawValue))
            }
            return .success(requestID: id, data: updateOperationJSON(record))

        case "doctor":
            let cliDoctor = CLILinkManager.doctor()
            let configValid: Bool
            let configMessage: String?
            do {
                _ = try ConfigLoader.loadReadOnly()
                configValid = true
                configMessage = nil
            } catch {
                configValid = false
                configMessage = error.localizedDescription
            }
            return .success(requestID: id, data: .object([
                "app_running": .bool(true),
                "app_version": .string(UpdateChecker.installedVersion),
                "ipc_ready": .bool(true),
                "config_path": .string(ConfigLoader.path),
                "config_valid": .bool(configValid),
                "config_error": configMessage.map { .string($0) } ?? .null,
                "cli_resolved_on_path": cliDoctor.resolvedOnPATH.map { .string($0) } ?? .null,
                "cli_shadowed_paths": .array(cliDoctor.shadowedPaths.map { .string($0) }),
                "brew_cask": cliDoctor.brewCask.map { .string($0) } ?? .null,
                "accessibility_granted": .bool(SystemPermissions.accessibilityGranted),
                "launch_at_login": .bool(LaunchAtLogin.isEnabled)
            ]))

        default:
            return .failure(
                requestID: id,
                code: "unsupported_method",
                message: "Unsupported IPC method `\(request.method)`.",
                exitCode: Int(CLIExitCode.notFound.rawValue)
            )
        }
    }

    private func handleUsage(requestID: String, params p: [String: JSONValue]) async -> IPCResponse {
        let providerFilter = p["provider"]?.stringValue.flatMap(CLIProviderSlug.parse)
        if let raw = p["provider"]?.stringValue, providerFilter == nil {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let accountFilter = p["account"]?.stringValue
        let windowFilter = p["window"]?.stringValue
        let forceRefresh = p["refresh"]?.boolValue ?? false
        let cachedOnly = p["cached"]?.boolValue ?? false

        let snapshots: [AccountSnapshot]
        let observedAt: Date?
        let freshness: String
        if cachedOnly {
            snapshots = store.snapshots.filter { !$0.isLoadingPlaceholder }
            observedAt = store.lastUpdated
            freshness = "cached"
        } else {
            let fetched = await store.fetchObservationalSnapshots(forceRefresh: forceRefresh)
            snapshots = fetched.snapshots
            observedAt = fetched.observedAt
            freshness = fetched.freshness
        }

        let filtered = snapshots.filter { snap in
            if let providerFilter, snap.provider != providerFilter { return false }
            if let accountFilter, snap.id != accountFilter { return false }
            return true
        }
        if let accountFilter, filtered.isEmpty {
            return .failure(requestID: requestID, code: "account_not_found", message: "No account found with id `\(accountFilter)`.", exitCode: Int(CLIExitCode.notFound.rawValue))
        }

        let now = Date()
        let rows = filtered.map {
            CLISerializers.accountSnapshotJSON($0, observedAt: observedAt, freshness: freshness, windowFilter: windowFilter, now: now)
        }
        let warnings: [JSONValue] = filtered.filter(\.isError).map {
            .object(["account_id": .string($0.id), "provider": .string(CLIProviderSlug.slug(for: $0.provider)), "message": .string($0.subtitle)])
        }
        let completeness = warnings.isEmpty ? "complete" : "partial"
        return .success(requestID: requestID, data: .object(["accounts": .array(rows)]), completeness: completeness, warnings: warnings)
    }

    private func handleUsageDaily(requestID: String, params p: [String: JSONValue]) async -> IPCResponse {
        let days = p["days"]?.intValue ?? 7
        guard (1...30).contains(days) else {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "--days must be between 1 and 30.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let providerFilter = p["provider"]?.stringValue.flatMap(CLIProviderSlug.parse)
        if let raw = p["provider"]?.stringValue, providerFilter == nil {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let outcome = await DailyActivityScanner.scan(dayCount: days)
        let filtered = outcome.activities
            .filter { providerFilter == nil || $0.provider == providerFilter }
            .sorted { lhs, rhs in
                if lhs.day != rhs.day { return lhs.day > rhs.day }
                return lhs.provider.rawValue < rhs.provider.rawValue
            }
        let rows = filtered.map { item -> JSONValue in
            let costs = Dictionary(uniqueKeysWithValues: item.costs.sortedMoney.map { ($0.currencyCode, JSONValue.double($0.amount)) })
            return .object([
                "day": .string(CLIDateFormatter.localDayString(item.day)),
                "provider": .string(CLIProviderSlug.slug(for: item.provider)),
                "tokens": .int(item.tokens),
                "costs": .object(costs)
            ])
        }
        let warnings = outcome.unreadable.map {
            JSONValue.object(["provider": .string(CLIProviderSlug.slug(for: $0)), "message": .string("Provider session store could not be read.")])
        }
        return .success(
            requestID: requestID,
            data: .object([
                "days": .int(days),
                "timezone": .string(TimeZone.current.identifier),
                "entries": .array(rows)
            ]),
            completeness: warnings.isEmpty ? "complete" : "partial",
            warnings: warnings
        )
    }

    private func handleUsageHistory(requestID: String, params p: [String: JSONValue]) -> IPCResponse {
        let providerFilter = p["provider"]?.stringValue.flatMap(CLIProviderSlug.parse)
        if let raw = p["provider"]?.stringValue, providerFilter == nil {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let accountFilter = p["account"]?.stringValue
        let sinceDate = p["since"]?.stringValue.flatMap(CLIDateFormatter.parseISO8601)
        if p["since"]?.stringValue != nil, sinceDate == nil {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Invalid --since date; use ISO-8601 or YYYY-MM-DD.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let untilDate = p["until"]?.stringValue.flatMap(CLIDateFormatter.parseISO8601)
        if p["until"]?.stringValue != nil, untilDate == nil {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Invalid --until date; use ISO-8601 or YYYY-MM-DD.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let limit = min(max(p["limit"]?.intValue ?? 100, 1), 500)
        let offset = p["cursor"]?.stringValue.flatMap(Int.init) ?? 0

        let filtered = store.history
            .filter { entry in
                if let providerFilter, entry.provider != providerFilter { return false }
                if let accountFilter, entry.accountID != accountFilter { return false }
                if let sinceDate, entry.timestamp < sinceDate { return false }
                if let untilDate, entry.timestamp > untilDate { return false }
                return true
            }
            .sorted { $0.timestamp > $1.timestamp }

        let slice = Array(filtered.dropFirst(max(0, offset)).prefix(limit))
        let nextCursor: JSONValue = (offset + slice.count < filtered.count) ? .string("\(offset + slice.count)") : .null
        let rows = slice.map { entry -> JSONValue in
            .object([
                "timestamp": .string(CLIDateFormatter.iso8601UTC(entry.timestamp)),
                "account_id": .string(entry.accountID),
                "account_name": .string(entry.accountName),
                "provider": .string(CLIProviderSlug.slug(for: entry.provider)),
                "remaining_ratio": entry.remainingRatio.map { .double($0) } ?? .null,
                "percent_left": entry.remainingRatio.map { .int(Int(($0 * 100).rounded())) } ?? .null,
                "primary": .string(entry.primary)
            ])
        }
        return .success(requestID: requestID, data: .object([
            "entries": .array(rows),
            "total": .int(filtered.count),
            "next_cursor": nextCursor
        ]))
    }

    private func handleUsageSpend(requestID: String, params p: [String: JSONValue]) async -> IPCResponse {
        let providerFilter = p["provider"]?.stringValue.flatMap(CLIProviderSlug.parse)
        if let raw = p["provider"]?.stringValue, providerFilter == nil {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let period = p["period"]?.stringValue?.lowercased()
        if let period, !["today", "week", "month", "all-time"].contains(period) {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "--period must be today|week|month|all-time.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let providers: Set<Provider>? = providerFilter.map { [$0] }
        let local = await SpendReportService.loadLocalTotals(providers: providers)
        let breakdowns = local.providerBreakdowns.map { item -> JSONValue in
            func currencyMap(_ dict: [String: Double]) -> JSONValue {
                .object(dict.mapValues { .double($0) })
            }
            var periods: [String: JSONValue] = [:]
            if period == nil || period == "today" {
                periods["today"] = .object(["amounts": currencyMap(item.todayByCurrency), "tokens": .double(item.todayTokens)])
            }
            if period == nil || period == "week" {
                periods["week"] = .object(["amounts": currencyMap(item.weekByCurrency), "tokens": .double(item.weekTokens)])
            }
            if period == nil || period == "month" {
                periods["month"] = .object(["amounts": currencyMap(item.monthByCurrency), "tokens": .double(item.monthTokens)])
            }
            if period == nil || period == "all-time" {
                periods["all_time"] = .object(["amounts": currencyMap(item.allTimeByCurrency), "tokens": .double(item.allTimeTokens)])
            }
            return .object([
                "provider": .string(CLIProviderSlug.slug(for: item.provider)),
                "provenance": .string(item.provenance),
                "periods": .object(periods)
            ])
        }
        let activeSessionCosts = store.activeAgents
            .filter { providerFilter == nil || $0.provider == providerFilter }
            .compactMap { agent -> JSONValue? in
                guard let usage = agent.sessionUsage, let cost = usage.cost else { return nil }
                return .object([
                    "agent_id": .int(Int(agent.id)),
                    "provider": .string(CLIProviderSlug.slug(for: agent.provider)),
                    "provenance": .string("active_session"),
                    "amount": .double(cost),
                    "currency": .string(usage.currencyCode),
                    "tokens_input": .int(usage.tokensInput),
                    "tokens_output": .int(usage.tokensOutput)
                ])
            }
        let currencyTotals = local.rows.map { row -> JSONValue in
            var obj: [String: JSONValue] = ["currency": .string(row.currencyCode)]
            if period == nil || period == "today" { obj["today"] = .double(row.today) }
            if period == nil || period == "week" { obj["week"] = .double(row.week) }
            if period == nil || period == "month" { obj["month"] = .double(row.month) }
            if period == nil || period == "all-time" { obj["all_time"] = .double(row.allTime) }
            return .object(obj)
        }
        return .success(requestID: requestID, data: .object([
            "timezone": .string(TimeZone.current.identifier),
            "currency_totals": .array(currencyTotals),
            "providers": .array(breakdowns),
            "active_sessions": .array(activeSessionCosts)
        ]))
    }

    private func handleResetsList(requestID: String, params p: [String: JSONValue]) async -> IPCResponse {
        let providerFilter = p["provider"]?.stringValue.flatMap(CLIProviderSlug.parse)
        if let raw = p["provider"]?.stringValue, providerFilter == nil {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let accountFilter = p["account"]?.stringValue
        let forceRefresh = p["refresh"]?.boolValue ?? false
        let cachedOnly = p["cached"]?.boolValue ?? false

        let snapshots: [AccountSnapshot]
        let observedAt: Date?
        let freshness: String
        if cachedOnly {
            snapshots = store.snapshots.filter { !$0.isLoadingPlaceholder }
            observedAt = store.lastUpdated
            freshness = "cached"
        } else {
            let fetched = await store.fetchObservationalSnapshots(forceRefresh: forceRefresh)
            snapshots = fetched.snapshots
            observedAt = fetched.observedAt
            freshness = fetched.freshness
        }

        let candidates = snapshots.filter { snap in
            guard snap.provider == .codex || snap.provider == .claudeCode || snap.id == accountFilter else { return false }
            if let providerFilter, snap.provider != providerFilter { return false }
            if let accountFilter, snap.id != accountFilter { return false }
            return true
        }
        if let accountFilter, candidates.isEmpty {
            return .failure(requestID: requestID, code: "account_not_found", message: "No account found with id `\(accountFilter)`.", exitCode: Int(CLIExitCode.notFound.rawValue))
        }
        let rows = candidates.map {
            CLISerializers.accountSnapshotJSON($0, observedAt: observedAt, freshness: freshness)
        }
        return .success(requestID: requestID, data: .object(["accounts": .array(rows)]))
    }

    private func handleResetsRedeem(requestID: String, params p: [String: JSONValue]) async -> IPCResponse {
        guard let accountID = p["account"]?.stringValue else {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Missing `--account <id>`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let grantID = p["grant"]?.stringValue
        let selectNext = p["next"]?.boolValue ?? false
        if grantID != nil && selectNext {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Pass either `--grant <id>` or `--next`, not both.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        if p["dry_run"]?.boolValue == true {
            switch store.planResetRedeem(accountID: accountID, creditID: grantID, selectNext: selectNext) {
            case .failure(let err):
                return .failure(requestID: requestID, code: err.code, message: err.message, exitCode: Int(err.exitCode.rawValue))
            case .success(let plan):
                return .success(requestID: requestID, data: .object([
                    "dry_run": .bool(true),
                    "account_id": .string(plan.accountID),
                    "account_name": .string(plan.accountName),
                    "provider": .string(CLIProviderSlug.slug(for: plan.provider)),
                    "grant_id": plan.grantID.map { .string($0) } ?? .null,
                    "grant_title": .string(plan.grantTitle),
                    "clears": .array(plan.clears.map { .string($0) }),
                    "expiry_at": plan.expiry.map { .string(CLIDateFormatter.iso8601UTC($0)) } ?? .null,
                    "eligible": .bool(plan.eligible),
                    "ineligible_reason": plan.reason.map { .string($0) } ?? .null
                ]))
            }
        }
        switch await store.redeemResetCreditAsync(accountID: accountID, creditID: grantID, selectNext: selectNext) {
        case .failure(let err):
            return .failure(requestID: requestID, code: err.code, message: err.message, exitCode: Int(err.exitCode.rawValue), details: err.details)
        case .success(let outcome):
            return .success(requestID: requestID, data: .object([
                "account_id": .string(outcome.accountID),
                "account_name": .string(outcome.accountName),
                "provider": .string(CLIProviderSlug.slug(for: outcome.provider)),
                "grant_id": outcome.grantID.map { .string($0) } ?? .null,
                "outcome": .string(outcome.outcome),
                "spent": .bool(outcome.spent),
                "detail": .string(outcome.detail),
                "verified_at": .string(CLIDateFormatter.iso8601UTC(outcome.verifiedAt))
            ]))
        }
    }

    private func handleRemoteConfigSet(requestID: String, params p: [String: JSONValue]) async -> IPCResponse {
        var newHost: RemoteControlServer.HostMode?
        if let raw = p["host"]?.stringValue {
            guard let parsed = parseRemoteHostMode(raw) else {
                return .failure(requestID: requestID, code: "invalid_arguments", message: "Invalid --host `\(raw)`. Expected localhost|local-network|tailscale|tunnel|custom.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            newHost = parsed
        }
        var newCompanion: RemoteControlServer.CompanionAppMode?
        if let raw = p["companion"]?.stringValue {
            guard let parsed = parseRemoteCompanionMode(raw) else {
                return .failure(requestID: requestID, code: "invalid_arguments", message: "Invalid --companion `\(raw)`. Expected same-host|localhost|local-network|hosted.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            newCompanion = parsed
        }
        var newLifetime: RemoteControlServer.SessionLifetime?
        if let raw = p["session_lifetime"]?.stringValue {
            guard let parsed = parseSessionLifetime(raw) else {
                return .failure(requestID: requestID, code: "invalid_arguments", message: "Invalid --session-lifetime `\(raw)`. Expected 1h|12h|1d|2d.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            newLifetime = parsed
        }
        var newPort: Int?
        if let portVal = p["tailscale_port"]?.intValue {
            if let err = RemoteControlServer.tailscaleHTTPSPortValidationMessage(portVal) {
                return .failure(requestID: requestID, code: "invalid_arguments", message: err, exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            newPort = portVal
        }
        let newCustomHost = p["custom_host"]?.stringValue
        let newTailscaleHost = p["tailscale_host"]?.stringValue
        let restartFlag = p["restart"]?.boolValue ?? false

        let effectiveHost = newHost ?? remoteServer.hostMode
        let effectiveCustom = newCustomHost ?? remoteServer.customHost
        if effectiveHost == .custom && effectiveCustom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Custom host mode requires `--custom-host <host>`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }

        let requiresRestart = remoteServer.isRunning && (
            (newHost != nil && newHost != remoteServer.hostMode)
            || (newCustomHost != nil && newCustomHost != remoteServer.customHost)
            || (newLifetime != nil && newLifetime != remoteServer.sessionLifetime)
        )
        if requiresRestart && !restartFlag && p["dry_run"]?.boolValue != true {
            return .failure(requestID: requestID, code: "precondition_failed", message: "Remote Control is running and this change requires restarting it. Pass `--restart`.", exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
        }

        if p["dry_run"]?.boolValue == true {
            return .success(requestID: requestID, data: .object([
                "dry_run": .bool(true),
                "requires_restart": .bool(requiresRestart),
                "broadens_reach": .bool(reachRank(effectiveHost) > reachRank(remoteServer.hostMode)),
                "current": remoteConfigJSON()
            ]))
        }

        let outcome = await remoteServer.applyConfiguration(
            hostMode: newHost,
            customHost: newCustomHost,
            companionAppMode: newCompanion,
            sessionLifetime: newLifetime,
            tailscaleHTTPSPort: newPort,
            manualTailscaleHost: newTailscaleHost,
            restartIfNeeded: restartFlag
        )
        return .success(requestID: requestID, data: .object([
            "restarted": .bool(outcome.restarted),
            "ready": .bool(outcome.ready),
            "config": remoteConfigJSON()
        ]))
    }

    private func handleEventsList(requestID: String, params p: [String: JSONValue]) -> IPCResponse {
        let kindFilter = p["kind"]?.stringValue.flatMap { TokiEventKind(rawValue: $0) }
        if let raw = p["kind"]?.stringValue, kindFilter == nil {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Unknown event kind `\(raw)`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let sinceDate = p["since"]?.stringValue.flatMap(CLIDateFormatter.parseISO8601)
        if p["since"]?.stringValue != nil, sinceDate == nil {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Invalid --since date.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let limit = min(max(p["limit"]?.intValue ?? 50, 1), 200)
        let offset = p["cursor"]?.stringValue.flatMap(Int.init) ?? 0
        let filtered = store.events.filter { event in
            if let kindFilter, event.kind != kindFilter { return false }
            if let sinceDate, event.timestamp < sinceDate { return false }
            return true
        }
        let slice = Array(filtered.dropFirst(max(0, offset)).prefix(limit))
        let nextCursor: JSONValue = (offset + slice.count < filtered.count) ? .string("\(offset + slice.count)") : .null
        return .success(requestID: requestID, data: .object([
            "events": .array(slice.map(CLISerializers.eventJSON)),
            "total": .int(filtered.count),
            "next_cursor": nextCursor
        ]))
    }

    private func handleServiceStatus(requestID: String, params p: [String: JSONValue]) async -> IPCResponse {
        let providerFilter = p["provider"]?.stringValue.flatMap(CLIProviderSlug.parse)
        if let raw = p["provider"]?.stringValue, providerFilter == nil {
            return .failure(requestID: requestID, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
        }
        let forceRefresh = p["refresh"]?.boolValue ?? false
        var statuses = store.serviceStatuses
        if forceRefresh || statuses.isEmpty {
            let tracked: Set<Provider>
            if let providerFilter {
                tracked = [providerFilter]
            } else {
                let fromSnapshots = Set(store.snapshots.map(\.provider)).union(store.activeAgents.map(\.provider))
                tracked = fromSnapshots.isEmpty ? [.claudeCode, .codex, .grok] : fromSnapshots
            }
            let sources = ServiceStatusSource.sources(covering: tracked)
            let fetched = await ServiceStatusClient.fetch(sources: sources, checkedAt: Date())
            statuses.merge(fetched) { _, new in new }
        }
        let rows = statuses.values
            .filter { providerFilter == nil || $0.provider == providerFilter }
            .sorted { $0.provider.rawValue < $1.provider.rawValue }
            .map(CLISerializers.serviceStatusJSON)
        return .success(requestID: requestID, data: .object(["services": .array(rows)]))
    }

    private func handleConfigMethod(_ method: String, requestID: String, params p: [String: JSONValue]) -> IPCResponse {
        switch method {
        case "config.show":
            do {
                let (value, _, rev) = try ConfigLoader.loadRawJSONReadOnly()
                return .success(requestID: requestID, data: .object([
                    "path": .string(ConfigLoader.path),
                    "revision": .string(rev),
                    "config": ConfigDocument.redactSecrets(value)
                ]))
            } catch {
                return .failure(requestID: requestID, code: "not_found", message: error.localizedDescription, exitCode: Int(CLIExitCode.notFound.rawValue))
            }
        case "config.get":
            guard let pointer = p["pointer"]?.stringValue else {
                return .failure(requestID: requestID, code: "invalid_arguments", message: "Missing JSON Pointer.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            do {
                let (value, _, rev) = try ConfigLoader.loadRawJSONReadOnly()
                let redacted = ConfigDocument.redactSecrets(value)
                let target = try JSONPointer.get(pointer, in: redacted)
                return .success(requestID: requestID, data: .object([
                    "pointer": .string(pointer),
                    "revision": .string(rev),
                    "value": target
                ]))
            } catch let error as JSONPointerError {
                let code = if case .notFound = error { "not_found" } else { "invalid_arguments" }
                let exit = if case .notFound = error { CLIExitCode.notFound } else { CLIExitCode.invalidArguments }
                return .failure(requestID: requestID, code: code, message: error.localizedDescription, exitCode: Int(exit.rawValue))
            } catch {
                return .failure(requestID: requestID, code: "operation_failed", message: error.localizedDescription, exitCode: Int(CLIExitCode.operationFailed.rawValue))
            }
        case "config.set":
            guard let pointer = p["pointer"]?.stringValue, let newValue = p["value"] else {
                return .failure(requestID: requestID, code: "invalid_arguments", message: "Missing pointer or value.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            let expectedRev = p["if_revision"]?.stringValue
            let dryRun = p["dry_run"]?.boolValue ?? false
            do {
                let (root, _, currentRev) = try ConfigLoader.loadRawJSONReadOnly()
                if let expectedRev, expectedRev != currentRev {
                    return .failure(requestID: requestID, code: "revision_conflict", message: "Config revision conflict: expected \(expectedRev), found \(currentRev).", exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
                }
                let updated = try JSONPointer.set(pointer, value: newValue, in: root)
                let encoded = try ConfigDocument.encodePretty(updated)
                _ = try ConfigLoader.validateRawData(encoded)
                if dryRun {
                    return .success(requestID: requestID, data: .object([
                        "dry_run": .bool(true),
                        "pointer": .string(pointer),
                        "current_revision": .string(currentRev),
                        "next_revision": .string(ConfigDocument.revision(of: encoded))
                    ]))
                }
                let newRev = try ConfigLoader.saveValidatedRawData(encoded, expectedRevision: currentRev)
                store.reloadConfig()
                return .success(requestID: requestID, data: .object([
                    "pointer": .string(pointer),
                    "revision": .string(newRev)
                ]))
            } catch let error as ConfigRevisionConflictError {
                return .failure(requestID: requestID, code: "revision_conflict", message: error.localizedDescription, exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
            } catch let error as JSONPointerError {
                return .failure(requestID: requestID, code: "invalid_arguments", message: error.localizedDescription, exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            } catch {
                return .failure(requestID: requestID, code: "invalid_config", message: error.localizedDescription, exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
        case "config.unset":
            guard let pointer = p["pointer"]?.stringValue else {
                return .failure(requestID: requestID, code: "invalid_arguments", message: "Missing pointer.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            let expectedRev = p["if_revision"]?.stringValue
            let dryRun = p["dry_run"]?.boolValue ?? false
            do {
                let (root, _, currentRev) = try ConfigLoader.loadRawJSONReadOnly()
                if let expectedRev, expectedRev != currentRev {
                    return .failure(requestID: requestID, code: "revision_conflict", message: "Config revision conflict: expected \(expectedRev), found \(currentRev).", exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
                }
                let updated = try JSONPointer.unset(pointer, in: root)
                let encoded = try ConfigDocument.encodePretty(updated)
                _ = try ConfigLoader.validateRawData(encoded)
                if dryRun {
                    return .success(requestID: requestID, data: .object([
                        "dry_run": .bool(true),
                        "pointer": .string(pointer),
                        "current_revision": .string(currentRev),
                        "next_revision": .string(ConfigDocument.revision(of: encoded))
                    ]))
                }
                let newRev = try ConfigLoader.saveValidatedRawData(encoded, expectedRevision: currentRev)
                store.reloadConfig()
                return .success(requestID: requestID, data: .object([
                    "pointer": .string(pointer),
                    "revision": .string(newRev)
                ]))
            } catch let error as ConfigRevisionConflictError {
                return .failure(requestID: requestID, code: "revision_conflict", message: error.localizedDescription, exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
            } catch let error as JSONPointerError {
                return .failure(requestID: requestID, code: "not_found", message: error.localizedDescription, exitCode: Int(CLIExitCode.notFound.rawValue))
            } catch {
                return .failure(requestID: requestID, code: "invalid_config", message: error.localizedDescription, exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
        case "config.apply":
            guard let rawText = p["raw_json"]?.stringValue, let rawData = rawText.data(using: .utf8) else {
                return .failure(requestID: requestID, code: "invalid_arguments", message: "Missing config document payload.", exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
            let expectedRev = p["if_revision"]?.stringValue
            let dryRun = p["dry_run"]?.boolValue ?? false
            do {
                let validated = try ConfigLoader.validateRawData(rawData)
                if let expectedRev {
                    let currentData = (try? Data(contentsOf: URL(fileURLWithPath: ConfigLoader.path))) ?? Data()
                    let currentRev = ConfigDocument.revision(of: currentData)
                    if expectedRev != currentRev {
                        return .failure(requestID: requestID, code: "revision_conflict", message: "Config revision conflict: expected \(expectedRev), found \(currentRev).", exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
                    }
                }
                if dryRun {
                    return .success(requestID: requestID, data: .object([
                        "dry_run": .bool(true),
                        "accounts_count": .int(validated.accounts.count),
                        "next_revision": .string(ConfigDocument.revision(of: rawData))
                    ]))
                }
                let newRev = try ConfigLoader.saveValidatedRawData(rawData, expectedRevision: expectedRev)
                store.reloadConfig()
                return .success(requestID: requestID, data: .object([
                    "accounts_count": .int(validated.accounts.count),
                    "revision": .string(newRev)
                ]))
            } catch let error as ConfigRevisionConflictError {
                return .failure(requestID: requestID, code: "revision_conflict", message: error.localizedDescription, exitCode: Int(CLIExitCode.preconditionFailed.rawValue))
            } catch {
                return .failure(requestID: requestID, code: "invalid_config", message: error.localizedDescription, exitCode: Int(CLIExitCode.invalidArguments.rawValue))
            }
        default:
            return .failure(requestID: requestID, code: "unsupported_method", message: "Unknown config method.", exitCode: Int(CLIExitCode.notFound.rawValue))
        }
    }

    private func remoteStatusJSON() -> JSONValue {
        let reach = RemoteControlServer.reach(for: remoteServer.hostMode)
        return .object([
            "running": .bool(remoteServer.isRunning),
            "starting": .bool(remoteServer.isStarting),
            "listening": .bool(remoteServer.isListening),
            "port": .int(remoteServer.port),
            "bind": .string(reach.bind),
            "access_policy": .string(reach.access),
            "host_mode": .string(remoteHostSlug(remoteServer.hostMode)),
            "companion_mode": .string(remoteCompanionSlug(remoteServer.companionAppMode)),
            "host": remoteServer.host.map { .string($0) } ?? .null,
            "redacted_url": CLISerializers.redactedURL(remoteServer.connectURL).map { .string($0) } ?? .null,
            "paired_devices_count": .int(remoteServer.pairedDevices.count),
            "last_error": remoteServer.lastError.map { .string($0) } ?? .null,
            "tunnel_error": remoteServer.tunnelError.map { .string($0) } ?? .null,
            "tailscale_serve_ready": remoteServer.tailscaleServeReady.map { .bool($0) } ?? .null
        ])
    }

    private func remoteConfigJSON() -> JSONValue {
        .object([
            "host_mode": .string(remoteHostSlug(remoteServer.hostMode)),
            "host_mode_scope": .string("session"),
            "custom_host": .string(remoteServer.customHost),
            "custom_host_scope": .string("session"),
            "companion_mode": .string(remoteCompanionSlug(remoteServer.companionAppMode)),
            "companion_mode_scope": .string("session"),
            "session_lifetime": .string(sessionLifetimeSlug(remoteServer.sessionLifetime)),
            "session_lifetime_scope": .string("session"),
            "tailscale_https_port": .int(remoteServer.tailscaleHTTPSPort),
            "tailscale_https_port_scope": .string("persisted"),
            "manual_tailscale_host": .string(remoteServer.manualTailscaleHost),
            "manual_tailscale_host_scope": .string("persisted")
        ])
    }

    private func tailscaleStatusJSON() -> JSONValue {
        .object([
            "cli_available": remoteServer.tailscaleCLIAvailable.map { .bool($0) } ?? .null,
            "dns_name": remoteServer.tailscaleDNSName.map { .string($0) } ?? .null,
            "manual_host": .string(remoteServer.manualTailscaleHost),
            "https_port": .int(remoteServer.tailscaleHTTPSPort),
            "serve_ready": remoteServer.tailscaleServeReady.map { .bool($0) } ?? .null,
            "serve_conflict": .bool(remoteServer.tailscaleServeConflict),
            "diagnostic": remoteServer.tailscaleStatusDiagnostic.map { .string($0) } ?? .null,
            "auto_serve_skipped": remoteServer.autoServeSkipped.map { .string($0) } ?? .null
        ])
    }

    private func updateStatusJSON() -> JSONValue {
        .object([
            "installed_version": .string(UpdateChecker.installedVersion),
            "marketing_version": .string(appVersion),
            "channel": .string(updateChecker.channel.rawValue),
            "automatic_updates": .bool(updateChecker.automaticUpdatesEnabled),
            "brew_managed": .bool(updateChecker.isBrewManaged),
            "brew_cask": updateChecker.installedCaskName.map { .string($0) } ?? .null,
            "is_checking": .bool(updateChecker.isChecking),
            "is_installing": .bool(updateChecker.isInstalling),
            "is_switching_cask": .bool(updateChecker.isSwitchingCask),
            "last_checked_at": updateChecker.lastCheckedAt.map { .string(CLIDateFormatter.iso8601UTC($0)) } ?? .null,
            "available_version": updateChecker.availableUpdate.map { .string($0.version) } ?? .null,
            "check_message": updateChecker.checkMessage.map { .string($0) } ?? .null
        ])
    }

    private func observationalUpdateJSON(_ check: ObservationalUpdateCheck) -> JSONValue {
        .object([
            "installed_version": .string(check.installedVersion),
            "channel": .string(check.channel.rawValue),
            "update_available": .bool(check.updateAvailable),
            "available_version": check.availableUpdate.map { .string($0.version) } ?? .null,
            "is_prerelease": check.availableUpdate.map { .bool($0.isPrerelease) } ?? .null,
            "release_url": check.availableUpdate.map { .string($0.releaseURL.absoluteString) } ?? .null,
            "why_update": check.availableUpdate?.whyUpdate.map { .string($0) } ?? .null,
            "message": .string(check.message),
            "checked_at": .string(CLIDateFormatter.iso8601UTC(check.checkedAt))
        ])
    }

    private func updateOperationJSON(_ record: UpdateOperationRecord) -> JSONValue {
        .object([
            "id": .string(record.id),
            "kind": .string(record.kind),
            "from_version": .string(record.fromVersion),
            "target_version": record.targetVersion.map { .string($0) } ?? .null,
            "target_channel": record.targetChannel.map { .string($0) } ?? .null,
            "status": .string(record.status),
            "message": .string(record.message),
            "created_at": .string(record.createdAt),
            "updated_at": .string(record.updatedAt)
        ])
    }

    private func remoteHostSlug(_ mode: RemoteControlServer.HostMode) -> String {
        switch mode {
        case .localhost: return "localhost"
        case .localNetwork: return "local-network"
        case .tailscale: return "tailscale"
        case .tunnel: return "tunnel"
        case .custom: return "custom"
        }
    }

    private func parseRemoteHostMode(_ raw: String) -> RemoteControlServer.HostMode? {
        switch raw.lowercased() {
        case "localhost": return .localhost
        case "local-network", "localnetwork", "lan": return .localNetwork
        case "tailscale": return .tailscale
        case "tunnel": return .tunnel
        case "custom": return .custom
        default: return nil
        }
    }

    private func remoteCompanionSlug(_ mode: RemoteControlServer.CompanionAppMode) -> String {
        switch mode {
        case .sameHost: return "same-host"
        case .localhost: return "localhost"
        case .localNetwork: return "local-network"
        case .hosted: return "hosted"
        }
    }

    private func parseRemoteCompanionMode(_ raw: String) -> RemoteControlServer.CompanionAppMode? {
        switch raw.lowercased() {
        case "same-host", "samehost": return .sameHost
        case "localhost": return .localhost
        case "local-network", "localnetwork": return .localNetwork
        case "hosted": return .hosted
        default: return nil
        }
    }

    private func sessionLifetimeSlug(_ lifetime: RemoteControlServer.SessionLifetime) -> String {
        switch lifetime {
        case .oneHour: return "1h"
        case .twelveHours: return "12h"
        case .oneDay: return "1d"
        case .twoDays: return "2d"
        }
    }

    private func parseSessionLifetime(_ raw: String) -> RemoteControlServer.SessionLifetime? {
        switch raw.lowercased() {
        case "1h": return .oneHour
        case "12h": return .twelveHours
        case "1d", "24h": return .oneDay
        case "2d", "48h": return .twoDays
        default: return nil
        }
    }

    private func reachRank(_ mode: RemoteControlServer.HostMode) -> Int {
        switch mode {
        case .localhost: return 0
        case .localNetwork: return 1
        case .tailscale: return 2
        case .custom: return 3
        case .tunnel: return 4
        }
    }
}
