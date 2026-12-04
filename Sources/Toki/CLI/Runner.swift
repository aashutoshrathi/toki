import Darwin
import Foundation
import os

enum CLIRunner {
    static func runSync(_ invocation: CLIInvocation) -> Int32 {
        _ = signal(SIGPIPE, SIG_IGN)
        _ = signal(SIGINT) { _ in
            CLITerminalStatus.clearFromSignalHandler()
            Darwin._exit(CLIExitCode.interrupted.rawValue)
        }
        if Thread.isMainThread {
            let done = OSAllocatedUnfairLock<Bool>(initialState: false)
            let exitCodeBox = OSAllocatedUnfairLock<Int32>(initialState: CLIExitCode.operationFailed.rawValue)
            let mainRunLoop = CFRunLoopGetMain()
            Task.detached(priority: .userInitiated) {
                let code = await run(invocation)
                exitCodeBox.withLock { $0 = code }
                done.withLock { $0 = true }
                if let mainRunLoop {
                    CFRunLoopStop(mainRunLoop)
                }
            }
            while !done.withLock({ $0 }) {
                CFRunLoopRunInMode(.defaultMode, 0.05, true)
            }
            return exitCodeBox.withLock { $0 }
        }
        let semaphore = DispatchSemaphore(value: 0)
        let exitCodeBox = OSAllocatedUnfairLock<Int32>(initialState: CLIExitCode.operationFailed.rawValue)
        Task.detached(priority: .userInitiated) {
            let code = await run(invocation)
            exitCodeBox.withLock { $0 = code }
            semaphore.signal()
        }
        semaphore.wait()
        return exitCodeBox.withLock { $0 }
    }

    static func run(_ invocation: CLIInvocation) async -> Int32 {
        let parsed: ParsedCLIRequest
        switch CLICommandParser.parse(arguments: invocation.arguments) {
        case .success(let req):
            parsed = req
        case .failure(let err):
            let globals = extractGlobalsBestEffort(invocation.arguments)
            let failure = CLICommandFailure(
                command: err.helpPath.isEmpty ? "toki" : err.helpPath.joined(separator: " "),
                code: err.code,
                message: err.message,
                exitCode: err.exitCode
            )
            CLIOutputRenderer.writeStderr(CLIOutputRenderer.renderFailure(failure, globals: globals))
            return err.exitCode.rawValue
        }

        if parsed.globals.showHelp {
            CLIOutputRenderer.writeStdout(CLICommandParser.renderHelp(for: parsed.commandPath))
            return CLIExitCode.ok.rawValue
        }

        if parsed.globals.showVersion {
            return await runVersion(globals: parsed.globals)
        }

        CLITerminalStatus.emit(.working, globals: parsed.globals)
        let result = await execute(parsed)
        CLITerminalStatus.emit(.clear, globals: parsed.globals)
        switch result {
        case .success(let output):
            if let rendered = CLIOutputRenderer.renderSuccess(output, globals: parsed.globals) {
                CLIOutputRenderer.writeStdout(rendered)
            }
            return CLIExitCode.ok.rawValue
        case .failure(let failure):
            CLIOutputRenderer.writeStderr(CLIOutputRenderer.renderFailure(failure, globals: parsed.globals))
            return failure.exitCode.rawValue
        }
    }

    private static func extractGlobalsBestEffort(_ arguments: [String]) -> CLIGlobalOptions {
        var g = CLIGlobalOptions()
        g.json = arguments.contains("--json")
        g.quiet = arguments.contains("--quiet") || arguments.contains("-q")
        g.noColor = arguments.contains("--no-color")
        return g
    }

    private static func runVersion(globals: CLIGlobalOptions) async -> Int32 {
        let paths = try? RuntimeDirectory.resolve()
        var appRunning = false
        if let paths, !globals.standalone {
            let req = IPCRequest(method: "handshake")
            if let resp = try? sendIPC(req, paths: paths, timeout: 1.5), resp.ok {
                appRunning = true
            }
        }
        let data: JSONValue = .object([
            "version": .string(UpdateChecker.installedVersion),
            "marketing_version": .string(appVersion),
            "schema_version": .int(IPCProtocol.schemaVersion),
            "protocol_version": .int(IPCProtocol.currentMajorVersion),
            "app_running": .bool(appRunning),
            "capabilities": .array(IPCProtocol.supportedCapabilities.map { .string($0) })
        ])
        let output = CLICommandOutput(
            command: "version",
            source: "cli",
            data: data,
            text: "Toki \(UpdateChecker.installedVersion)",
            quietText: UpdateChecker.installedVersion
        )
        if let rendered = CLIOutputRenderer.renderSuccess(output, globals: globals) {
            CLIOutputRenderer.writeStdout(rendered)
        }
        return CLIExitCode.ok.rawValue
    }

    static func execute(_ req: ParsedCLIRequest) async -> Result<CLICommandOutput, CLICommandFailure> {
        let paths: RuntimePaths
        do {
            paths = try RuntimeDirectory.resolve()
        } catch {
            return .failure(CLICommandFailure(
                command: req.commandName,
                code: "unsafe_runtime_path",
                message: error.localizedDescription,
                exitCode: .permissionOrConfirmation
            ))
        }

        guard let spec = CLICommandRegistry.spec(for: req.commandPath) else {
            return .failure(CLICommandFailure(
                command: req.commandName,
                code: "invalid_arguments",
                message: "Unknown command `\(req.commandName)`.",
                exitCode: .invalidArguments
            ))
        }

        let confirmed: Bool
        switch resolveConfirmation(req: req, paths: paths) {
        case .success(let value):
            confirmed = value
        case .failure(let guardFailure):
            return .failure(guardFailure)
        }

        // Local-only commands never need IPC.
        switch req.commandPath {
        case ["config", "path"]:
            return .success(CLICommandOutput(
                command: req.commandName,
                source: "standalone",
                data: .object(["path": .string(ConfigLoader.path)]),
                text: ConfigLoader.path,
                quietText: ConfigLoader.path
            ))
        case ["config", "validate"]:
            return executeConfigValidate(req)
        case ["config", "edit"]:
            return await executeConfigEdit(req, paths: paths)
        case ["cli", "install"]:
            return executeCLIInstall(req)
        case ["cli", "uninstall"]:
            return executeCLIUninstall(req)
        case ["cli", "doctor"]:
            return executeCLIDoctor(req)
        case ["logs"]:
            return executeLogs(req)
        default:
            break
        }

        let useIPC = !req.globals.standalone
        if useIPC {
            switch await tryRouteViaApp(req: req, spec: spec, confirmed: confirmed, paths: paths) {
            case .handled(let result):
                return result
            case .appNotRunning:
                if req.globals.appOnly {
                    return .failure(CLICommandFailure(
                        command: req.commandName,
                        code: "app_required",
                        message: "Toki.app is not running. Start Toki or omit `--app-only`.",
                        exitCode: .unavailable
                    ))
                }
            }
        }

        // App is absent or --standalone was requested.
        switch spec.route {
        case .uiAction:
            if req.commandPath == ["close"] || req.commandPath == ["quit"] {
                let key = req.commandPath == ["close"] ? "closed" : "quitting"
                return .success(CLICommandOutput(
                    command: req.commandName,
                    source: "standalone",
                    data: .object([key: .bool(true), "app_running": .bool(false)]),
                    text: "Toki is not running."
                ))
            }
            if req.globals.standalone {
                return .failure(CLICommandFailure(
                    command: req.commandName,
                    code: "app_required",
                    message: "`toki \(req.commandName)` requires the Toki GUI app and cannot run with `--standalone`.",
                    exitCode: .unavailable
                ))
            }
            return await launchAppAndDispatch(req: req, background: false, confirmed: confirmed, paths: paths)

        case .appOnly:
            if req.commandPath == ["remote", "stop"] {
                return .success(CLICommandOutput(
                    command: req.commandName,
                    source: "standalone",
                    data: .object(["running": .bool(false), "app_running": .bool(false)]),
                    text: "Remote Control is stopped (Toki is not running)."
                ))
            }
            if req.hasFlag("dry-run") {
                return .failure(CLICommandFailure(
                    command: req.commandName,
                    code: "app_required",
                    message: "`toki \(req.commandName) --dry-run` requires the running Toki app to preview live state; `--dry-run` never launches Toki.app.",
                    exitCode: .unavailable
                ))
            }
            if req.hasFlag("launch") && !req.globals.standalone {
                return await launchAppAndDispatch(req: req, background: true, confirmed: confirmed, paths: paths)
            }
            let hint = spec.boolFlags.contains("launch")
                ? " Start Toki or pass `--launch`."
                : " Start Toki (`toki open`) and retry."
            return .failure(CLICommandFailure(
                command: req.commandName,
                code: "app_required",
                message: "`toki \(req.commandName)` requires the running Toki app.\(hint)",
                exitCode: .unavailable
            ))

        case .appOrStandalone, .localOnly:
            return await executeStandalone(req: req, confirmed: confirmed, paths: paths)
        }
    }

    private enum IPCRouteAttempt {
        case handled(Result<CLICommandOutput, CLICommandFailure>)
        case appNotRunning
    }

    private static func tryRouteViaApp(
        req: ParsedCLIRequest,
        spec: CLICommandSpec,
        confirmed: Bool,
        paths: RuntimePaths
    ) async -> IPCRouteAttempt {
        let handshake: IPCResponse
        do {
            handshake = try sendIPC(IPCRequest(method: "handshake"), paths: paths, timeout: min(req.globals.timeout, 3))
        } catch let error as UnixSocketError {
            switch error {
            case .connectFailed:
                // Check if an older GUI holds the lock without IPC.
                if let ownerPID = try? InstanceLock.probeOwnerPID(at: paths.lockURL), ownerPID > 0 {
                    return .handled(.failure(CLICommandFailure(
                        command: req.commandName,
                        code: "protocol_mismatch",
                        message: "Toki is running (PID \(ownerPID)) but its IPC server is unavailable. Relaunch Toki.",
                        exitCode: .unavailable
                    )))
                }
                return .appNotRunning
            case .unsafeSocket(let msg), .peerRejected(let msg):
                return .handled(.failure(CLICommandFailure(
                    command: req.commandName,
                    code: "unsafe_runtime_path",
                    message: msg,
                    exitCode: .permissionOrConfirmation
                )))
            case .timeout(let msg):
                return .handled(.failure(CLICommandFailure(
                    command: req.commandName,
                    code: "timeout",
                    message: msg,
                    exitCode: .timeoutOrUnknown
                )))
            default:
                return .appNotRunning
            }
        } catch {
            return .appNotRunning
        }

        guard handshake.ok, let hData = handshake.data else {
            return .handled(.failure(CLICommandFailure(
                command: req.commandName,
                code: handshake.error?.code ?? "protocol_mismatch",
                message: handshake.error?.message ?? "Toki IPC handshake failed.",
                exitCode: .unavailable
            )))
        }

        if let mismatch = validateEnvironmentOverrides(handshakeData: hData, req: req) {
            return .handled(.failure(mismatch))
        }

        return .handled(dispatchIPCCommand(req: req, isMutation: spec.isMutation, confirmed: confirmed, paths: paths))
    }

    private static func validateEnvironmentOverrides(
        handshakeData: JSONValue,
        req: ParsedCLIRequest
    ) -> CLICommandFailure? {
        let env = ProcessInfo.processInfo.environment
        if env["TOKI_CONFIG"] != nil || env["TOKENBAR_CONFIG"] != nil {
            guard let appConfigPath = handshakeData["config_path"]?.stringValue, !appConfigPath.isEmpty else {
                return CLICommandFailure(
                    command: req.commandName,
                    code: "config_path_mismatch",
                    message: "TOKI_CONFIG is set, but the running Toki app did not report its config path. Pass `--standalone` to operate on the custom file.",
                    exitCode: .preconditionFailed
                )
            }
            let expectedConfig = URL(fileURLWithPath: ConfigLoader.path).standardizedFileURL.path
            let reportedConfig = URL(fileURLWithPath: appConfigPath).standardizedFileURL.path
            if reportedConfig != expectedConfig {
                return CLICommandFailure(
                    command: req.commandName,
                    code: "config_path_mismatch",
                    message: "TOKI_CONFIG (`\(expectedConfig)`) differs from the running Toki app (`\(reportedConfig)`). Pass `--standalone` to operate on the custom file.",
                    exitCode: .preconditionFailed
                )
            }
        }
        if env["TOKI_STATE"] != nil || env["TOKENBAR_STATE"] != nil {
            guard let appStatePath = handshakeData["state_path"]?.stringValue, !appStatePath.isEmpty else {
                return CLICommandFailure(
                    command: req.commandName,
                    code: "state_path_mismatch",
                    message: "TOKI_STATE is set, but the running Toki app did not report its state path. Pass `--standalone` to operate on the custom state file.",
                    exitCode: .preconditionFailed
                )
            }
            let expectedState = URL(fileURLWithPath: StateLoader.path).standardizedFileURL.path
            let reportedState = URL(fileURLWithPath: appStatePath).standardizedFileURL.path
            if reportedState != expectedState {
                return CLICommandFailure(
                    command: req.commandName,
                    code: "state_path_mismatch",
                    message: "TOKI_STATE (`\(expectedState)`) differs from the running Toki app (`\(reportedState)`). Pass `--standalone` to operate on the custom state file.",
                    exitCode: .preconditionFailed
                )
            }
        }
        return nil
    }

    private static func launchAppAndDispatch(
        req: ParsedCLIRequest,
        background: Bool,
        confirmed: Bool,
        paths: RuntimePaths
    ) async -> Result<CLICommandOutput, CLICommandFailure> {
        let appURL = UpdateInstaller.installedAppURL()
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            return .failure(CLICommandFailure(
                command: req.commandName,
                code: "app_required",
                message: "Toki.app was not found at \(appURL.path).",
                exitCode: .unavailable
            ))
        }
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if background {
            launcher.arguments = ["-g", "-a", appURL.path, "--args", CLIInvocationClassifier.backgroundGUIFlag]
        } else {
            launcher.arguments = ["-a", appURL.path]
        }
        do {
            try launcher.run()
            launcher.waitUntilExit()
            guard launcher.terminationStatus == 0 else {
                return .failure(CLICommandFailure(
                    command: req.commandName,
                    code: "gui_session_unavailable",
                    message: "macOS could not launch Toki.app (exit \(launcher.terminationStatus)).",
                    exitCode: .unavailable
                ))
            }
        } catch {
            return .failure(CLICommandFailure(
                command: req.commandName,
                code: "gui_session_unavailable",
                message: "Could not launch Toki.app: \(error.localizedDescription)",
                exitCode: .unavailable
            ))
        }

        let deadline = Date().addingTimeInterval(min(req.globals.timeout, 10))
        while Date() < deadline {
            if let resp = try? sendIPC(IPCRequest(method: "handshake"), paths: paths, timeout: 1), resp.ok {
                guard let hData = resp.data else {
                    return .failure(CLICommandFailure(
                        command: req.commandName,
                        code: "protocol_mismatch",
                        message: "Toki IPC handshake returned no payload.",
                        exitCode: .unavailable
                    ))
                }
                if let mismatch = validateEnvironmentOverrides(handshakeData: hData, req: req) {
                    return .failure(mismatch)
                }
                let spec = CLICommandRegistry.spec(for: req.commandPath)
                return dispatchIPCCommand(req: req, isMutation: spec?.isMutation ?? false, confirmed: confirmed, paths: paths)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        return .failure(CLICommandFailure(
            command: req.commandName,
            code: "timeout",
            message: "Launched Toki.app, but IPC did not become ready before timeout.",
            exitCode: .timeoutOrUnknown
        ))
    }

    private static func dispatchIPCCommand(
        req: ParsedCLIRequest,
        isMutation: Bool,
        confirmed: Bool,
        paths: RuntimePaths
    ) -> Result<CLICommandOutput, CLICommandFailure> {
        let built: IPCRequest
        switch buildIPCRequest(for: req, confirmed: confirmed) {
        case .success(let ipcReq): built = ipcReq
        case .failure(let err): return .failure(err)
        }

        do {
            let resp = try sendIPC(built, paths: paths, timeout: req.globals.timeout)
            if resp.ok, let data = resp.data {
                let text = formatOutputText(for: req, data: data)
                let quiet = formatQuietText(for: req, data: data)
                return .success(CLICommandOutput(
                    command: req.commandName,
                    requestID: resp.requestID,
                    source: "app",
                    completeness: resp.completeness,
                    warnings: resp.warnings,
                    data: data,
                    text: text,
                    quietText: quiet
                ))
            }
            let err = resp.error
            let exit = CLIExitCode(rawValue: Int32(err?.exitCode ?? Int(CLIExitCode.operationFailed.rawValue))) ?? .operationFailed
            return .failure(CLICommandFailure(
                command: req.commandName,
                requestID: resp.requestID,
                source: "app",
                code: err?.code ?? "operation_failed",
                message: err?.message ?? "IPC command failed.",
                exitCode: exit,
                details: err?.details
            ))
        } catch let error as UnixSocketError {
            switch error {
            case .disconnectedAfterSend:
                if isMutation {
                    return .failure(CLICommandFailure(
                        command: req.commandName,
                        requestID: built.requestID,
                        source: "app",
                        code: "outcome_unknown",
                        message: "Connection closed after dispatching mutation `\(req.commandName)`. Inspect current state before retrying.",
                        exitCode: .timeoutOrUnknown
                    ))
                }
                return .failure(CLICommandFailure(
                    command: req.commandName,
                    requestID: built.requestID,
                    source: "app",
                    code: "operation_failed",
                    message: error.localizedDescription,
                    exitCode: .operationFailed
                ))
            case .timeout(let msg):
                return .failure(CLICommandFailure(
                    command: req.commandName,
                    requestID: built.requestID,
                    source: "app",
                    code: isMutation ? "outcome_unknown" : "timeout",
                    message: msg,
                    exitCode: .timeoutOrUnknown
                ))
            case .unsafeSocket(let msg), .peerRejected(let msg):
                return .failure(CLICommandFailure(
                    command: req.commandName,
                    requestID: built.requestID,
                    source: "app",
                    code: "unsafe_runtime_path",
                    message: msg,
                    exitCode: .permissionOrConfirmation
                ))
            default:
                return .failure(CLICommandFailure(
                    command: req.commandName,
                    requestID: built.requestID,
                    source: "app",
                    code: "operation_failed",
                    message: error.localizedDescription,
                    exitCode: .operationFailed
                ))
            }
        } catch {
            return .failure(CLICommandFailure(
                command: req.commandName,
                requestID: built.requestID,
                source: "app",
                code: "operation_failed",
                message: error.localizedDescription,
                exitCode: .operationFailed
            ))
        }
    }

    private static func sendIPC(_ request: IPCRequest, paths: RuntimePaths, timeout: TimeInterval) throws -> IPCResponse {
        let payload = try JSONEncoder().encode(request)
        let replyData = try UnixSocketClient.send(payload: payload, to: paths.socketURL, timeout: timeout)
        return try JSONDecoder().decode(IPCResponse.self, from: replyData)
    }

    private static func buildIPCRequest(for req: ParsedCLIRequest, confirmed: Bool = false) -> Result<IPCRequest, CLICommandFailure> {
        var params: [String: JSONValue] = [:]
        if req.hasFlag("dry-run") { params["dry_run"] = .bool(true) }
        if req.hasFlag("refresh") { params["refresh"] = .bool(true) }
        if req.hasFlag("cached") { params["cached"] = .bool(true) }
        if req.hasFlag("show-secret") { params["show_secret"] = .bool(true) }
        if req.hasFlag("show-sensitive") { params["show_sensitive"] = .bool(true) }
        if req.hasFlag("restart") { params["restart"] = .bool(true) }
        if req.hasFlag("next") { params["next"] = .bool(true) }

        for (k, values) in req.flags {
            let key = k.replacingOccurrences(of: "-", with: "_")
            if let last = values.last {
                if ["days", "limit", "tailscale_port"].contains(key), let intVal = Int(last) {
                    params[key] = .int(intVal)
                } else if key == "by", let dbl = Double(last) {
                    params[key] = .double(dbl)
                } else {
                    params[key] = .string(last)
                }
            }
        }

        let method: String
        switch req.commandPath {
        case ["status"]: method = "status"
        case ["providers", "list"]: method = "providers.list"
        case ["accounts", "list"]: method = "accounts.list"
        case ["accounts", "rename"]:
            method = "accounts.rename"
            params["id"] = .string(req.positionals[0])
        case ["accounts", "adjust"]:
            method = "accounts.adjust"
            params["id"] = .string(req.positionals[0])
            guard let rawBy = req.flagValue("by"), let by = Double(rawBy) else {
                return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "--by requires a number.", exitCode: .invalidArguments))
            }
            params["by"] = .double(by)
        case ["accounts", "reset-tracking"]:
            method = "accounts.reset_tracking"
            params["id"] = .string(req.positionals[0])
        case ["accounts", "switch"]:
            method = "accounts.switch"
            params["id"] = .string(req.positionals[0])
        case ["usage"]:
            method = "usage.get"
            if req.hasFlag("refresh") && req.hasFlag("cached") {
                return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Use either --refresh or --cached, not both.", exitCode: .invalidArguments))
            }
        case ["usage", "daily"]: method = "usage.daily"
        case ["usage", "history"]: method = "usage.history"
        case ["usage", "spend"]: method = "usage.spend"
        case ["resets", "list"]:
            method = "resets.list"
            if req.hasFlag("refresh") && req.hasFlag("cached") {
                return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Use either --refresh or --cached, not both.", exitCode: .invalidArguments))
            }
        case ["resets", "redeem"]: method = "resets.redeem"
        case ["resets", "rules", "get"]: method = "resets.rules.get"
        case ["resets", "rules", "set"]:
            method = "resets.rules.set"
            if !req.hasFlag("dry-run") {
                params["confirmed"] = .bool(confirmed)
            }
        case ["agents", "list"]: method = "agents.list"
        case ["agents", "attention"]: method = "agents.attention"
        case ["agents", "open"], ["agents", "terminate"]:
            method = req.commandPath[1] == "open" ? "agents.open" : "agents.terminate"
            guard let id = Int(req.positionals[0]) else {
                return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Agent ID must be an integer.", exitCode: .invalidArguments))
            }
            params["id"] = .int(id)
        case ["remote", "status"]: method = "remote.status"
        case ["remote", "start"]: method = "remote.start"
        case ["remote", "stop"]: method = "remote.stop"
        case ["remote", "restart"]: method = "remote.restart"
        case ["remote", "config", "get"]: method = "remote.config.get"
        case ["remote", "config", "set"]: method = "remote.config.set"
        case ["remote", "tailscale", "status"]: method = "remote.tailscale.status"
        case ["remote", "tailscale", "enable-serve"]: method = "remote.tailscale.enable_serve"
        case ["remote", "url"]: method = "remote.url"
        case ["remote", "pairing-code"]: method = "remote.pairing_code"
        case ["remote", "devices", "list"]: method = "remote.devices.list"
        case ["remote", "devices", "revoke"]:
            method = "remote.devices.revoke"
            params["id"] = .string(req.positionals[0])
        case ["open"]:
            method = "ui.open"
            if let dest = req.positionals.first { params["destination"] = .string(dest) }
        case ["toggle"]: method = "ui.toggle"
        case ["close"]: method = "ui.close"
        case ["highlight"]: method = "ui.highlight"
        case ["quit"]: method = "ui.quit"
        case ["sessions", "status"]: method = "sessions.status"
        case ["sessions", "start"]: method = "sessions.start"
        case ["sessions", "stop"]: method = "sessions.stop"
        case ["events", "list"]: method = "events.list"
        case ["events", "clear"]: method = "events.clear"
        case ["service", "status"]: method = "service.status"
        case ["config", "show"]: method = "config.show"
        case ["config", "get"]:
            method = "config.get"
            params["pointer"] = .string(req.positionals[0])
        case ["config", "set"]:
            method = "config.set"
            let pointer = req.positionals[0]
            params["pointer"] = .string(pointer)
            switch readConfigSetValue(req: req, pointer: pointer) {
            case .success(let val): params["value"] = val
            case .failure(let err): return .failure(err)
            }
        case ["config", "unset"]:
            method = "config.unset"
            params["pointer"] = .string(req.positionals[0])
        case ["config", "apply"]:
            method = "config.apply"
            switch readDocumentInput(req: req) {
            case .success(let text): params["raw_json"] = .string(text)
            case .failure(let err): return .failure(err)
            }
        case ["config", "reload"]: method = "config.reload"
        case ["prefs", "list"]: method = "prefs.list"
        case ["prefs", "get"]:
            method = "prefs.get"
            params["key"] = .string(req.positionals[0])
        case ["prefs", "set"]:
            method = "prefs.set"
            params["key"] = .string(req.positionals[0])
            params["value"] = .string(req.positionals[1])
        case ["update", "status"]: method = "update.status"
        case ["update", "check"]: method = "update.check"
        case ["update", "channel", "get"]: method = "update.channel.get"
        case ["update", "channel", "set"]:
            method = "update.channel.set"
            params["channel"] = .string(req.positionals[0])
        case ["update", "automatic", "get"]: method = "update.automatic.get"
        case ["update", "automatic", "set"]:
            method = "update.automatic.set"
            let raw = req.positionals[0].lowercased()
            guard raw == "on" || raw == "off" || raw == "true" || raw == "false" else {
                return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Expected `on` or `off`.", exitCode: .invalidArguments))
            }
            params["enabled"] = .bool(raw == "on" || raw == "true")
        case ["update", "install"]: method = "update.install"
        case ["update", "operation"]:
            method = "update.operation"
            params["id"] = .string(req.positionals[0])
        case ["doctor"]: method = "doctor"
        default:
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unhandled command `\(req.commandName)`.", exitCode: .invalidArguments))
        }
        return .success(IPCRequest(method: method, params: params))
    }

    private static func readConfigSetValue(req: ParsedCLIRequest, pointer: String) -> Result<JSONValue, CLICommandFailure> {
        let sources = [req.flagValue("value-json") != nil, req.flagValue("value-file") != nil, req.hasFlag("value-stdin")].filter { $0 }.count
        guard sources == 1 else {
            return .failure(CLICommandFailure(
                command: req.commandName,
                code: "invalid_arguments",
                message: "Provide exactly one of --value-json, --value-file, or --value-stdin.",
                exitCode: .invalidArguments
            ))
        }
        if ConfigDocument.pointerTouchesSecret(pointer), req.flagValue("value-json") != nil {
            return .failure(CLICommandFailure(
                command: req.commandName,
                code: "invalid_arguments",
                message: "Secret fields (`apiKey`, `apiKeyCommand`) must be passed via --value-file or --value-stdin rather than command-line flags.",
                exitCode: .invalidArguments
            ))
        }
        let data: Data
        if let raw = req.flagValue("value-json") {
            data = Data(raw.utf8)
        } else if let filePath = req.flagValue("value-file") {
            do {
                data = try Data(contentsOf: URL(fileURLWithPath: expandedPath(filePath)))
            } catch {
                return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Could not read `\(filePath)`: \(error.localizedDescription)", exitCode: .invalidArguments))
            }
        } else {
            data = FileHandle.standardInput.readDataToEndOfFile()
        }
        guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Value is not valid JSON.", exitCode: .invalidArguments))
        }
        return .success(decoded)
    }

    private static func readDocumentInput(req: ParsedCLIRequest) -> Result<String, CLICommandFailure> {
        let hasFile = req.flagValue("file") != nil
        let hasStdin = req.hasFlag("stdin")
        guard hasFile != hasStdin else {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Provide either --file PATH or --stdin.", exitCode: .invalidArguments))
        }
        let data: Data
        if let path = req.flagValue("file") {
            do {
                data = try Data(contentsOf: URL(fileURLWithPath: expandedPath(path)))
            } catch {
                return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Could not read `\(path)`: \(error.localizedDescription)", exitCode: .invalidArguments))
            }
        } else {
            data = FileHandle.standardInput.readDataToEndOfFile()
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_config", message: "Input is not valid UTF-8.", exitCode: .invalidArguments))
        }
        return .success(text)
    }

    private static func loadEffectivePreferencesForGate(req: ParsedCLIRequest, paths: RuntimePaths) -> AppPreferences? {
        if !req.globals.standalone,
           let resp = try? sendIPC(IPCRequest(method: "resets.rules.get"), paths: paths, timeout: 1.5),
           resp.ok,
           let data = resp.data {
            var prefs = AppPreferences()
            prefs.autoResetEnabled = data["enabled"]?.boolValue ?? false
            prefs.autoResetWeeklyPercentLeft = data["weekly_percent_left"]?.intValue
            prefs.autoResetWeeklyMinHoursRemaining = data["weekly_min_hours_remaining"]?.intValue ?? prefs.autoResetWeeklyMinHoursRemaining
            prefs.autoResetMinutesBeforeExpiry = data["expiry_within_minutes"]?.intValue
            return prefs
        }
        return (try? StateLoader.loadReadOnly())?.preferences
    }

    static func checkConfirmationGate(req: ParsedCLIRequest, paths: RuntimePaths? = nil) -> CLICommandFailure? {
        if case .failure(let failure) = resolveConfirmation(req: req, paths: paths) {
            return failure
        }
        return nil
    }

    private static func resolveConfirmation(req: ParsedCLIRequest, paths: RuntimePaths? = nil) -> Result<Bool, CLICommandFailure> {
        if req.hasFlag("yes") {
            return .success(true)
        }
        if req.hasFlag("dry-run") {
            return .success(false)
        }
        let needsConfirm: Bool
        let description: String
        switch req.commandPath {
        case ["resets", "redeem"]:
            needsConfirm = true
            description = "redeem a banked reset credit for account `\(req.flagValue("account") ?? "")`"
        case ["resets", "rules", "set"]:
            let currentPrefs = paths.flatMap { loadEffectivePreferencesForGate(req: req, paths: $0) }
                ?? (try? StateLoader.loadReadOnly())?.preferences
            if let currentPrefs {
                switch CLIPrefsHelper.applyAutoResetRules(
                    enabledRaw: req.flagValue("enabled"),
                    weeklyLeftRaw: req.flagValue("weekly-left"),
                    weeklyMinHoursRaw: req.flagValue("weekly-min-hours"),
                    expiryMinutesRaw: req.flagValue("expiry-within-minutes"),
                    to: currentPrefs
                ) {
                case .failure:
                    return .success(false)
                case .success(let (_, expands)):
                    needsConfirm = expands
                }
            } else {
                let enabling = ["on", "true", "yes", "1"].contains(req.flagValue("enabled")?.lowercased() ?? "")
                let changingRule = req.flagValue("weekly-left") != nil
                    || req.flagValue("weekly-min-hours") != nil
                    || req.flagValue("expiry-within-minutes") != nil
                needsConfirm = enabling || changingRule
            }
            description = "enable or broaden automatic reset redemption rules"
        case ["agents", "terminate"]:
            needsConfirm = true
            description = "send SIGTERM to active agent `\(req.positionals.first ?? "")`"
        case ["remote", "devices", "revoke"]:
            needsConfirm = true
            description = "revoke paired Remote Control device `\(req.positionals.first ?? "")`"
        case ["remote", "stop"]:
            needsConfirm = true
            description = "stop the active Remote Control server"
        case ["remote", "restart"]:
            needsConfirm = true
            description = "restart the active Remote Control server"
        case ["remote", "tailscale", "enable-serve"]:
            needsConfirm = true
            description = "configure `tailscale serve` HTTPS forwarding for Remote Control"
        case ["remote", "config", "set"]:
            let host = req.flagValue("host")?.lowercased()
            let broad = host == "tunnel" || host == "custom" || host == "local-network" || req.hasFlag("restart")
            needsConfirm = broad
            description = "update Remote Control network reach or restart the server"
        case ["config", "apply"], ["config", "unset"]:
            needsConfirm = true
            description = "modify ~/.toki/config.json via `toki \(req.commandName)`"
        case ["events", "clear"]:
            needsConfirm = true
            description = "clear all recorded Toki events"
        case ["accounts", "reset-tracking"], ["accounts", "switch"]:
            needsConfirm = true
            description = "run `toki \(req.commandName)` for account `\(req.positionals.first ?? "")`"
        case ["update", "channel", "set"]:
            needsConfirm = true
            description = "switch Toki update channel to `\(req.positionals.first ?? "")`"
        case ["update", "automatic", "set"]:
            let enabling = ["on", "true"].contains(req.positionals.first?.lowercased() ?? "")
            needsConfirm = enabling
            description = "enable automatic Toki update installation"
        case ["update", "install"]:
            needsConfirm = true
            description = "download, install, and restart Toki with the available update"
        case ["quit"]:
            needsConfirm = true
            description = "quit the running Toki menu-bar app"
        case ["cli", "uninstall"]:
            needsConfirm = true
            description = "remove the toki CLI symlink"
        default:
            needsConfirm = false
            description = ""
        }

        guard needsConfirm else { return .success(false) }

        if req.globals.json || isatty(STDIN_FILENO) != 1 || isatty(STDOUT_FILENO) != 1 {
            return .failure(CLICommandFailure(
                command: req.commandName,
                code: "confirmation_required",
                message: "Refusing to \(description) without `--yes` in non-interactive or JSON mode (preview with `--dry-run`).",
                exitCode: .permissionOrConfirmation
            ))
        }

        CLITerminalStatus.emit(.blockedPermission, globals: req.globals)
        defer { CLITerminalStatus.emit(.clear, globals: req.globals) }
        fputs("Confirm: \(description)? [y/N] ", stderr)
        fflush(stderr)
        guard let line = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              line == "y" || line == "yes" else {
            return .failure(CLICommandFailure(
                command: req.commandName,
                code: "confirmation_required",
                message: "Cancelled by user.",
                exitCode: .permissionOrConfirmation
            ))
        }
        return .success(true)
    }

    // MARK: - Standalone Execution

    private static func executeStandalone(req: ParsedCLIRequest, confirmed: Bool, paths: RuntimePaths) async -> Result<CLICommandOutput, CLICommandFailure> {
        switch req.commandPath {
        case ["status"]:
            return executeStandaloneStatus(req)
        case ["providers", "list"]:
            let data: JSONValue = .object(["providers": .array(CLIProviderSlug.allProviders.map(CLISerializers.providerJSON))])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
        case ["accounts", "list"]:
            return executeStandaloneAccountsList(req)
        case ["usage"]:
            return await executeStandaloneUsage(req)
        case ["usage", "daily"]:
            return await executeStandaloneDaily(req)
        case ["usage", "history"]:
            return executeStandaloneHistory(req)
        case ["usage", "spend"]:
            return await executeStandaloneSpend(req)
        case ["resets", "list"]:
            return await executeStandaloneResetsList(req)
        case ["resets", "rules", "get"]:
            let state = (try? StateLoader.loadReadOnly()) ?? UsageState()
            let data = CLISerializers.autoResetRulesJSON(state.preferences)
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
        case ["resets", "rules", "set"]:
            return executeStandaloneLockedStateWrite(req: req, paths: paths) { state in
                switch CLIPrefsHelper.applyAutoResetRules(
                    enabledRaw: req.flagValue("enabled"),
                    weeklyLeftRaw: req.flagValue("weekly-left"),
                    weeklyMinHoursRaw: req.flagValue("weekly-min-hours"),
                    expiryMinutesRaw: req.flagValue("expiry-within-minutes"),
                    to: state.preferences
                ) {
                case .failure(let err): return .failure(err)
                case .success(let (next, expands)):
                    if req.hasFlag("dry-run") {
                        return .success((shouldSave: false, data: .object([
                            "dry_run": .bool(true),
                            "expands_redemption": .bool(expands),
                            "rules": CLISerializers.autoResetRulesJSON(next)
                        ])))
                    }
                    if expands && !confirmed {
                        return .failure(CLICommandFailure(
                            command: req.commandName,
                            source: "standalone",
                            code: "confirmation_required",
                            message: "Broadening or enabling auto-reset rules requires confirmation (--yes).",
                            exitCode: .permissionOrConfirmation
                        ))
                    }
                    state.preferences = next
                    return .success((shouldSave: true, data: CLISerializers.autoResetRulesJSON(next)))
                }
            }
        case ["agents", "list"], ["agents", "attention"]:
            let onlyAttention = req.commandPath[1] == "attention"
            let providerFilter = req.flagValue("provider").flatMap(CLIProviderSlug.parse)
            if let raw = req.flagValue("provider"), providerFilter == nil {
                return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: .invalidArguments))
            }
            let scanned = await ActiveAgentScanner.scan()
            let filtered = scanned
                .filter { providerFilter == nil || $0.provider == providerFilter }
                .filter { !onlyAttention || $0.needsInput }
            let rows = filtered.map(CLISerializers.activeAgentJSON)
            let data: JSONValue = .object(["agents": .array(rows), "count": .int(rows.count)])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: CLISerializers.formatAgentsText(agents: rows)))
        case ["remote", "status"]:
            let data: JSONValue = .object([
                "running": .bool(false),
                "starting": .bool(false),
                "listening": .bool(false),
                "app_running": .bool(false),
                "port": .int(RemoteControlServer.companionPort)
            ])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: "Remote Control: stopped (Toki app not running)"))
        case ["remote", "config", "get"]:
            let defaults = updateDefaults()
            let savedPort = defaults.integer(forKey: "toki.remoteControl.tailscaleHTTPSPort")
            let port = RemoteControlServer.validatedTailscaleHTTPSPort(savedPort)
            let manualHost = defaults.string(forKey: "toki.remoteControl.manualTailscaleHost") ?? ""
            let data: JSONValue = .object([
                "host_mode": .string("default"),
                "host_mode_scope": .string("session"),
                "companion_mode": .string("same-host"),
                "companion_mode_scope": .string("session"),
                "session_lifetime": .string("12h"),
                "session_lifetime_scope": .string("session"),
                "tailscale_https_port": .int(port),
                "tailscale_https_port_scope": .string("persisted"),
                "manual_tailscale_host": .string(manualHost),
                "manual_tailscale_host_scope": .string("persisted")
            ])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
        case ["remote", "tailscale", "status"]:
            let defaults = updateDefaults()
            let port = RemoteControlServer.validatedTailscaleHTTPSPort(defaults.integer(forKey: "toki.remoteControl.tailscaleHTTPSPort"))
            let status = RemoteControlServer.readTailscaleStatus()
            let serve = RemoteControlServer.readTailscaleServe(port: port)
            let ready: JSONValue
            switch serve.state {
            case .ready: ready = .bool(true)
            case .conflict, .notServing: ready = .bool(false)
            case .unreadable: ready = .null
            }
            let data: JSONValue = .object([
                "cli_available": .bool(status.cliAvailable),
                "dns_name": (status.name ?? serve.host).map { .string($0) } ?? .null,
                "https_port": .int(port),
                "serve_ready": ready,
                "serve_conflict": .bool(serve.state == .conflict),
                "diagnostic": status.diagnostic.map { .string($0) } ?? .null
            ])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
        case ["sessions", "status"]:
            let state = (try? StateLoader.loadReadOnly()) ?? UsageState()
            if let session = state.session {
                let data: JSONValue = .object([
                    "active": .bool(true),
                    "started_at": .string(CLIDateFormatter.iso8601UTC(session.startedAt)),
                    "elapsed_seconds": .int(Int(Date().timeIntervalSince(session.startedAt))),
                    "burn": .null
                ])
                return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: "Active session started \(CLIDateFormatter.iso8601UTC(session.startedAt)) (start Toki for live burn)."))
            }
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: .object(["active": .bool(false)]), text: "No active session."))
        case ["events", "list"]:
            return executeStandaloneEventsList(req)
        case ["events", "clear"]:
            return executeStandaloneLockedStateWrite(req: req, paths: paths) { state in
                let count = state.events.count
                if req.hasFlag("dry-run") {
                    return .success((shouldSave: false, data: .object(["dry_run": .bool(true), "count": .int(count)])))
                }
                state.events = []
                state.eventLastRecordedAt = [:]
                return .success((shouldSave: true, data: .object(["cleared": .int(count)])))
            }
        case ["service", "status"]:
            return await executeStandaloneServiceStatus(req)
        case ["config", "show"], ["config", "get"], ["config", "set"], ["config", "unset"], ["config", "apply"]:
            return executeStandaloneConfig(req, paths: paths)
        case ["prefs", "list"]:
            let state = (try? StateLoader.loadReadOnly()) ?? UsageState()
            let data = CLISerializers.preferencesJSON(state.preferences)
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
        case ["prefs", "get"]:
            let state = (try? StateLoader.loadReadOnly()) ?? UsageState()
            let key = req.positionals[0]
            switch CLIPrefsHelper.get(key: key, from: state.preferences) {
            case .failure(let err): return .failure(err)
            case .success(let val):
                let data: JSONValue = .object(["key": .string(key), "value": val])
                return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: "\(key) = \(formatScalar(val))", quietText: formatScalar(val)))
            }
        case ["prefs", "set"]:
            let key = req.positionals[0]
            let rawValue = req.positionals[1]
            return executeStandaloneLockedStateWrite(req: req, paths: paths) { state in
                switch CLIPrefsHelper.apply(key: key, rawValue: rawValue, to: state.preferences) {
                case .failure(let err): return .failure(err)
                case .success(let next):
                    let rendered = (try? CLIPrefsHelper.get(key: key, from: next).get()) ?? .null
                    if req.hasFlag("dry-run") {
                        return .success((shouldSave: false, data: .object(["dry_run": .bool(true), "key": .string(key), "value": rendered])))
                    }
                    state.preferences = next
                    return .success((shouldSave: true, data: .object(["key": .string(key), "value": rendered])))
                }
            }
        case ["update", "status"], ["update", "check"], ["update", "channel", "get"], ["update", "channel", "set"],
             ["update", "automatic", "get"], ["update", "automatic", "set"], ["update", "operation"]:
            return await executeStandaloneUpdates(req: req, confirmed: confirmed, paths: paths)
        case ["doctor"]:
            return executeStandaloneDoctor(req)
        default:
            return .failure(CLICommandFailure(
                command: req.commandName,
                code: "app_required",
                message: "`toki \(req.commandName)` requires the running Toki app.",
                exitCode: .unavailable
            ))
        }
    }

    private static func executeStandaloneStatus(_ req: ParsedCLIRequest) -> Result<CLICommandOutput, CLICommandFailure> {
        let state = (try? StateLoader.loadReadOnly()) ?? UsageState()
        var latestByAccount: [String: UsageHistoryEntry] = [:]
        for entry in state.history {
            if let existing = latestByAccount[entry.accountID] {
                if entry.timestamp > existing.timestamp { latestByAccount[entry.accountID] = entry }
            } else {
                latestByAccount[entry.accountID] = entry
            }
        }
        let accountRows = latestByAccount.values.sorted { $0.accountName < $1.accountName }.map { entry -> JSONValue in
            .object([
                "id": .string(entry.accountID),
                "name": .string(entry.accountName),
                "provider": .string(CLIProviderSlug.slug(for: entry.provider)),
                "primary": .string(entry.primary),
                "remaining_ratio": entry.remainingRatio.map { .double($0) } ?? .null,
                "percent_left": entry.remainingRatio.map { .int(Int(($0 * 100).rounded())) } ?? .null,
                "freshness": .string("historical"),
                "observed_at": .string(CLIDateFormatter.iso8601UTC(entry.timestamp))
            ])
        }
        let data: JSONValue = .object([
            "app_running": .bool(false),
            "app_version": .string(UpdateChecker.installedVersion),
            "agents_awaiting_input": .null,
            "remote_control": .object(["running": .bool(false)]),
            "accounts": .array(accountRows)
        ])
        return .success(CLICommandOutput(
            command: req.commandName,
            source: "standalone",
            data: data,
            text: CLISerializers.formatStatusText(data)
        ))
    }

    private static func executeStandaloneAccountsList(_ req: ParsedCLIRequest) -> Result<CLICommandOutput, CLICommandFailure> {
        let providerFilter = req.flagValue("provider").flatMap(CLIProviderSlug.parse)
        if let raw = req.flagValue("provider"), providerFilter == nil {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: .invalidArguments))
        }
        let accounts = (try? ConfigLoader.loadReadOnly().config.accounts) ?? []
        let rows = accounts
            .filter { providerFilter == nil || $0.provider == providerFilter }
            .map { acct -> JSONValue in
                .object([
                    "id": .string(acct.id),
                    "name": .string(acct.name),
                    "provider": .string(CLIProviderSlug.slug(for: acct.provider)),
                    "provider_display_name": .string(acct.provider.displayName),
                    "can_adjust": .bool(acct.provider.isConsumerTracked),
                    "supports_resets": .bool(acct.provider == .codex || acct.provider == .claudeCode)
                ])
            }
        let data: JSONValue = .object(["accounts": .array(rows)])
        return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
    }

    private static func executeStandaloneUsage(_ req: ParsedCLIRequest) async -> Result<CLICommandOutput, CLICommandFailure> {
        if req.hasFlag("refresh") && req.hasFlag("cached") {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Use either --refresh or --cached, not both.", exitCode: .invalidArguments))
        }
        let providerFilter = req.flagValue("provider").flatMap(CLIProviderSlug.parse)
        if let raw = req.flagValue("provider"), providerFilter == nil {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: .invalidArguments))
        }
        let accountFilter = req.flagValue("account")
        let windowFilter = req.flagValue("window")

        if req.hasFlag("cached") {
            let statusResult = executeStandaloneStatus(req)
            if case .success(let statusOut) = statusResult, let allAccounts = statusOut.data["accounts"]?.arrayValue {
                let filtered = allAccounts.filter { acct in
                    if let providerFilter, acct["provider"]?.stringValue != CLIProviderSlug.slug(for: providerFilter) { return false }
                    if let accountFilter, acct["id"]?.stringValue != accountFilter { return false }
                    return true
                }
                if let accountFilter, filtered.isEmpty {
                    return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "account_not_found", message: "No cached history for account `\(accountFilter)`.", exitCode: .notFound))
                }
                let data: JSONValue = .object(["accounts": .array(filtered)])
                return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: CLISerializers.formatUsageText(accounts: filtered)))
            }
        }

        let config = (try? ConfigLoader.loadReadOnly().config) ?? AppConfig(refreshMinutes: nil, accountLabels: nil, accounts: [], aiInstructions: nil)
        let state = (try? StateLoader.loadReadOnly()) ?? UsageState()
        let allowsKeychain = req.hasFlag("allow-keychain")
        let allowsKeyCommands = req.hasFlag("allow-key-commands")

        let response = await UsageFetcher.fetch(
            config: config,
            state: state,
            previousSnapshots: [],
            minimumRefreshInterval: 0,
            allowsKeychain: allowsKeychain,
            allowsKeyCommands: allowsKeyCommands
        )
        let filtered = response.snapshots.filter { snap in
            if let providerFilter, snap.provider != providerFilter { return false }
            if let accountFilter, snap.id != accountFilter { return false }
            return true
        }
        if let accountFilter, filtered.isEmpty {
            return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "account_not_found", message: "No account found with id `\(accountFilter)`.", exitCode: .notFound))
        }
        let now = Date()
        let rows = filtered.map {
            CLISerializers.accountSnapshotJSON($0, observedAt: response.fetchedAt, freshness: "fresh", windowFilter: windowFilter, now: now)
        }
        let warnings: [JSONValue] = filtered.filter(\.isError).map { snap in
            let combinedText = ([snap.subtitle] + snap.metrics.map(\.value)).joined(separator: " ")
            let isRestricted = combinedText.contains("standalone mode")
                || (!allowsKeychain && (
                    combinedText.contains("Keychain (not approved yet")
                    || combinedText.contains("Keychain reads are not approved")
                ))
            let message: String
            if snap.subtitle.contains("standalone mode") {
                message = snap.subtitle
            } else if isRestricted && snap.provider == .claudeCode {
                message = "Claude Code Keychain access is disabled in standalone mode; open Toki.app or pass --allow-keychain."
            } else if isRestricted && snap.provider == .codex {
                message = "Codex Keychain access is disabled in standalone mode; open Toki.app or pass --allow-keychain."
            } else {
                message = snap.subtitle
            }
            return .object([
                "account_id": .string(snap.id),
                "provider": .string(CLIProviderSlug.slug(for: snap.provider)),
                "code": .string(isRestricted ? "credential_access_restricted" : "provider_unavailable"),
                "message": .string(message)
            ])
        }
        let data: JSONValue = .object(["accounts": .array(rows)])
        return .success(CLICommandOutput(
            command: req.commandName,
            source: "standalone",
            completeness: warnings.isEmpty ? "complete" : "partial",
            warnings: warnings,
            data: data,
            text: CLISerializers.formatUsageText(accounts: rows)
        ))
    }

    private static func executeStandaloneResetsList(_ req: ParsedCLIRequest) async -> Result<CLICommandOutput, CLICommandFailure> {
        switch await executeStandaloneUsage(req) {
        case .failure(let err): return .failure(err)
        case .success(let usageOut):
            let accountFilter = req.flagValue("account")
            let accounts = (usageOut.data["accounts"]?.arrayValue ?? []).filter { acct in
                let supports = acct["supports_resets"]?.boolValue ?? false
                return supports || (accountFilter != nil && acct["id"]?.stringValue == accountFilter)
            }
            let data: JSONValue = .object(["accounts": .array(accounts)])
            return .success(CLICommandOutput(
                command: req.commandName,
                source: "standalone",
                completeness: usageOut.completeness,
                warnings: usageOut.warnings,
                data: data,
                text: CLISerializers.formatResetsText(accounts: accounts)
            ))
        }
    }

    private static func executeStandaloneDaily(_ req: ParsedCLIRequest) async -> Result<CLICommandOutput, CLICommandFailure> {
        let days = req.flagValue("days").flatMap(Int.init) ?? 7
        guard (1...30).contains(days) else {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "--days must be between 1 and 30.", exitCode: .invalidArguments))
        }
        let providerFilter = req.flagValue("provider").flatMap(CLIProviderSlug.parse)
        if let raw = req.flagValue("provider"), providerFilter == nil {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: .invalidArguments))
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
        let data: JSONValue = .object([
            "days": .int(days),
            "timezone": .string(TimeZone.current.identifier),
            "entries": .array(rows)
        ])
        return .success(CLICommandOutput(
            command: req.commandName,
            source: "standalone",
            completeness: warnings.isEmpty ? "complete" : "partial",
            warnings: warnings,
            data: data,
            text: formatOutputText(for: req, data: data)
        ))
    }

    private static func executeStandaloneHistory(_ req: ParsedCLIRequest) -> Result<CLICommandOutput, CLICommandFailure> {
        let state = (try? StateLoader.loadReadOnly()) ?? UsageState()
        let providerFilter = req.flagValue("provider").flatMap(CLIProviderSlug.parse)
        if let raw = req.flagValue("provider"), providerFilter == nil {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: .invalidArguments))
        }
        let accountFilter = req.flagValue("account")
        let sinceDate = req.flagValue("since").flatMap(CLIDateFormatter.parseISO8601)
        if req.flagValue("since") != nil, sinceDate == nil {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Invalid --since date.", exitCode: .invalidArguments))
        }
        let untilDate = req.flagValue("until").flatMap(CLIDateFormatter.parseISO8601)
        if req.flagValue("until") != nil, untilDate == nil {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Invalid --until date.", exitCode: .invalidArguments))
        }
        let limit = min(max(req.flagValue("limit").flatMap(Int.init) ?? 100, 1), 500)
        let offset = req.flagValue("cursor").flatMap(Int.init) ?? 0
        let filtered = state.history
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
        let data: JSONValue = .object(["entries": .array(rows), "total": .int(filtered.count), "next_cursor": nextCursor])
        return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
    }

    private static func executeStandaloneSpend(_ req: ParsedCLIRequest) async -> Result<CLICommandOutput, CLICommandFailure> {
        let providerFilter = req.flagValue("provider").flatMap(CLIProviderSlug.parse)
        if let raw = req.flagValue("provider"), providerFilter == nil {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: .invalidArguments))
        }
        let period = req.flagValue("period")?.lowercased()
        if let period, !["today", "week", "month", "all-time"].contains(period) {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "--period must be today|week|month|all-time.", exitCode: .invalidArguments))
        }
        let providers: Set<Provider>? = providerFilter.map { [$0] }
        let local = await SpendReportService.loadLocalTotals(providers: providers)
        let breakdowns = local.providerBreakdowns.map { item -> JSONValue in
            func currencyMap(_ dict: [String: Double]) -> JSONValue { .object(dict.mapValues { .double($0) }) }
            var periods: [String: JSONValue] = [:]
            if period == nil || period == "today" { periods["today"] = .object(["amounts": currencyMap(item.todayByCurrency), "tokens": .double(item.todayTokens)]) }
            if period == nil || period == "week" { periods["week"] = .object(["amounts": currencyMap(item.weekByCurrency), "tokens": .double(item.weekTokens)]) }
            if period == nil || period == "month" { periods["month"] = .object(["amounts": currencyMap(item.monthByCurrency), "tokens": .double(item.monthTokens)]) }
            if period == nil || period == "all-time" { periods["all_time"] = .object(["amounts": currencyMap(item.allTimeByCurrency), "tokens": .double(item.allTimeTokens)]) }
            return .object([
                "provider": .string(CLIProviderSlug.slug(for: item.provider)),
                "provenance": .string(item.provenance),
                "periods": .object(periods)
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
        let data: JSONValue = .object([
            "timezone": .string(TimeZone.current.identifier),
            "currency_totals": .array(currencyTotals),
            "providers": .array(breakdowns),
            "active_sessions": .array([])
        ])
        return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
    }

    private static func executeStandaloneEventsList(_ req: ParsedCLIRequest) -> Result<CLICommandOutput, CLICommandFailure> {
        let state = (try? StateLoader.loadReadOnly()) ?? UsageState()
        let kindFilter = req.flagValue("kind").flatMap { TokiEventKind(rawValue: $0) }
        if let raw = req.flagValue("kind"), kindFilter == nil {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unknown event kind `\(raw)`.", exitCode: .invalidArguments))
        }
        let sinceDate = req.flagValue("since").flatMap(CLIDateFormatter.parseISO8601)
        let limit = min(max(req.flagValue("limit").flatMap(Int.init) ?? 50, 1), 200)
        let offset = req.flagValue("cursor").flatMap(Int.init) ?? 0
        let filtered = state.events
            .filter { (kindFilter == nil || $0.kind == kindFilter) && (sinceDate == nil || $0.timestamp >= sinceDate!) }
            .sorted { $0.timestamp > $1.timestamp }
        let slice = Array(filtered.dropFirst(max(0, offset)).prefix(limit))
        let nextCursor: JSONValue = (offset + slice.count < filtered.count) ? .string("\(offset + slice.count)") : .null
        let data: JSONValue = .object([
            "events": .array(slice.map(CLISerializers.eventJSON)),
            "total": .int(filtered.count),
            "next_cursor": nextCursor
        ])
        return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
    }

    private static func executeStandaloneServiceStatus(_ req: ParsedCLIRequest) async -> Result<CLICommandOutput, CLICommandFailure> {
        let providerFilter = req.flagValue("provider").flatMap(CLIProviderSlug.parse)
        if let raw = req.flagValue("provider"), providerFilter == nil {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unknown provider `\(raw)`.", exitCode: .invalidArguments))
        }
        let tracked: Set<Provider>
        if let providerFilter {
            tracked = [providerFilter]
        } else {
            let configured = Set(((try? ConfigLoader.loadReadOnly().config.accounts) ?? []).map(\.provider))
            tracked = configured.isEmpty ? [.claudeCode, .codex, .grok] : configured
        }
        let sources = ServiceStatusSource.sources(covering: tracked)
        let fetched = await ServiceStatusClient.fetch(sources: sources, checkedAt: Date())
        let rows = fetched.values.sorted { $0.provider.rawValue < $1.provider.rawValue }.map(CLISerializers.serviceStatusJSON)
        let data: JSONValue = .object(["services": .array(rows)])
        return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
    }

    private static func executeStandaloneLockedStateWrite(
        req: ParsedCLIRequest,
        paths: RuntimePaths,
        mutate: (inout UsageState) -> Result<(shouldSave: Bool, data: JSONValue), CLICommandFailure>
    ) -> Result<CLICommandOutput, CLICommandFailure> {
        guard let lock = try? InstanceLock.acquire(at: paths.lockURL, timeout: min(req.globals.timeout, 3)) else {
            return .failure(CLICommandFailure(command: req.commandName, code: "busy", message: "Could not acquire Toki state lock; another Toki process is active.", exitCode: .preconditionFailed))
        }
        defer { lock.release() }
        var state: UsageState
        do {
            state = try StateLoader.loadReadOnly() ?? UsageState()
        } catch {
            return .failure(CLICommandFailure(command: req.commandName, code: "write_failed", message: "Existing usage-state.json is unreadable: \(error.localizedDescription)", exitCode: .operationFailed))
        }
        switch mutate(&state) {
        case .failure(let err):
            return .failure(err)
        case .success(let outcome):
            if outcome.shouldSave {
                do {
                    try StateLoader.saveThrowing(state)
                } catch {
                    return .failure(CLICommandFailure(command: req.commandName, code: "write_failed", message: error.localizedDescription, exitCode: .operationFailed))
                }
            }
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: outcome.data, text: formatOutputText(for: req, data: outcome.data)))
        }
    }

    private static func executeStandaloneConfig(_ req: ParsedCLIRequest, paths: RuntimePaths) -> Result<CLICommandOutput, CLICommandFailure> {
        switch req.commandPath[1] {
        case "show":
            do {
                let (value, _, rev) = try ConfigLoader.loadRawJSONReadOnly()
                let redacted = ConfigDocument.redactSecrets(value)
                let data: JSONValue = .object(["path": .string(ConfigLoader.path), "revision": .string(rev), "config": redacted])
                let pretty = (try? String(data: ConfigDocument.encodePretty(redacted), encoding: .utf8)) ?? ""
                return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: pretty, quietText: pretty))
            } catch {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "not_found", message: error.localizedDescription, exitCode: .notFound))
            }
        case "get":
            let pointer = req.positionals[0]
            do {
                let (value, _, rev) = try ConfigLoader.loadRawJSONReadOnly()
                let target = try JSONPointer.get(pointer, in: ConfigDocument.redactSecrets(value))
                let data: JSONValue = .object(["pointer": .string(pointer), "revision": .string(rev), "value": target])
                let rendered = formatScalar(target)
                return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: rendered, quietText: rendered))
            } catch let error as JSONPointerError {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "not_found", message: error.localizedDescription, exitCode: .notFound))
            } catch {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "operation_failed", message: error.localizedDescription, exitCode: .operationFailed))
            }
        case "set", "unset", "apply":
            guard let lock = try? InstanceLock.acquire(at: paths.lockURL, timeout: min(req.globals.timeout, 3)) else {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "busy", message: "Could not acquire Toki config lock.", exitCode: .preconditionFailed))
            }
            defer { lock.release() }
            let expectedRev = req.flagValue("if-revision")
            let dryRun = req.hasFlag("dry-run")
            do {
                let encoded: Data
                let currentRev: String
                if req.commandPath[1] == "apply" {
                    let text: String
                    switch readDocumentInput(req: req) {
                    case .success(let t): text = t
                    case .failure(let err): return .failure(err)
                    }
                    encoded = Data(text.utf8)
                    _ = try ConfigLoader.validateRawData(encoded)
                    let existing = (try? Data(contentsOf: URL(fileURLWithPath: ConfigLoader.path))) ?? Data()
                    currentRev = ConfigDocument.revision(of: existing)
                } else {
                    let (root, _, rev) = try ConfigLoader.loadRawJSONReadOnly()
                    currentRev = rev
                    let pointer = req.positionals[0]
                    let updated: JSONValue
                    if req.commandPath[1] == "set" {
                        let newValue: JSONValue
                        switch readConfigSetValue(req: req, pointer: pointer) {
                        case .success(let v): newValue = v
                        case .failure(let err): return .failure(err)
                        }
                        updated = try JSONPointer.set(pointer, value: newValue, in: root)
                    } else {
                        updated = try JSONPointer.unset(pointer, in: root)
                    }
                    encoded = try ConfigDocument.encodePretty(updated)
                    _ = try ConfigLoader.validateRawData(encoded)
                }
                if let expectedRev, expectedRev != currentRev {
                    return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "revision_conflict", message: "Config revision conflict: expected \(expectedRev), found \(currentRev).", exitCode: .preconditionFailed))
                }
                if dryRun {
                    let data: JSONValue = .object([
                        "dry_run": .bool(true),
                        "current_revision": .string(currentRev),
                        "next_revision": .string(ConfigDocument.revision(of: encoded))
                    ])
                    return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: "Config edit validated (dry run)."))
                }
                let newRev = try ConfigLoader.saveValidatedRawData(encoded, expectedRevision: currentRev)
                let data: JSONValue = .object(["path": .string(ConfigLoader.path), "revision": .string(newRev)])
                return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: "Updated \(ConfigLoader.path) (rev \(newRev.prefix(12)))."))
            } catch let error as ConfigRevisionConflictError {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "revision_conflict", message: error.localizedDescription, exitCode: .preconditionFailed))
            } catch let error as JSONPointerError {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "invalid_arguments", message: error.localizedDescription, exitCode: .invalidArguments))
            } catch {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "invalid_config", message: error.localizedDescription, exitCode: .invalidArguments))
            }
        default:
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unsupported config command.", exitCode: .invalidArguments))
        }
    }

    private static func executeConfigValidate(_ req: ParsedCLIRequest) -> Result<CLICommandOutput, CLICommandFailure> {
        let data: Data
        let targetLabel: String
        if let file = req.flagValue("file") {
            let path = expandedPath(file)
            targetLabel = path
            do {
                data = try Data(contentsOf: URL(fileURLWithPath: path))
            } catch {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "invalid_arguments", message: "Could not read `\(path)`: \(error.localizedDescription)", exitCode: .invalidArguments))
            }
        } else if req.hasFlag("stdin") {
            targetLabel = "<stdin>"
            data = FileHandle.standardInput.readDataToEndOfFile()
        } else {
            targetLabel = ConfigLoader.path
            do {
                data = try Data(contentsOf: URL(fileURLWithPath: targetLabel))
            } catch {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "not_found", message: "Config file not found at \(targetLabel).", exitCode: .notFound))
            }
        }
        do {
            let config = try ConfigLoader.validateRawData(data)
            let rev = ConfigDocument.revision(of: data)
            let out: JSONValue = .object([
                "valid": .bool(true),
                "source": .string(targetLabel),
                "accounts_count": .int(config.accounts.count),
                "revision": .string(rev)
            ])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: out, text: "Valid config (\(config.accounts.count) accounts, rev \(rev.prefix(12)))."))
        } catch {
            return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "invalid_config", message: error.localizedDescription, exitCode: .invalidArguments))
        }
    }

    private static func executeConfigEdit(_ req: ParsedCLIRequest, paths: RuntimePaths) async -> Result<CLICommandOutput, CLICommandFailure> {
        guard !req.globals.json, isatty(STDIN_FILENO) == 1 else {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "`toki config edit` requires an interactive terminal. Use `config set` or `config apply` for scripting.", exitCode: .invalidArguments))
        }
        let editor = ProcessInfo.processInfo.environment["VISUAL"]
            ?? ProcessInfo.processInfo.environment["EDITOR"]
            ?? "vi"
        let original: Data
        do {
            original = try Data(contentsOf: URL(fileURLWithPath: ConfigLoader.path))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            original = Data()
        } catch {
            return .failure(CLICommandFailure(command: req.commandName, code: "operation_failed", message: "Could not read config: \(error.localizedDescription)", exitCode: .operationFailed))
        }
        let originalRev = ConfigDocument.revision(of: original)
        let editorInput = original.isEmpty ? Data("{\n  \"accounts\": []\n}\n".utf8) : original
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("toki-config-edit-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        do {
            try SecureStore.write(data: editorInput, to: tempURL)
        } catch {
            return .failure(CLICommandFailure(command: req.commandName, code: "write_failed", message: error.localizedDescription, exitCode: .operationFailed))
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "\(editor) \"$1\"", "sh", tempURL.path]
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return .failure(CLICommandFailure(command: req.commandName, code: "operation_failed", message: "Could not launch editor `\(editor)`: \(error.localizedDescription)", exitCode: .operationFailed))
        }
        guard proc.terminationStatus == 0 else {
            return .failure(CLICommandFailure(command: req.commandName, code: "operation_failed", message: "Editor exited with status \(proc.terminationStatus).", exitCode: .operationFailed))
        }
        guard let edited = try? Data(contentsOf: tempURL) else {
            return .failure(CLICommandFailure(command: req.commandName, code: "operation_failed", message: "Could not read edited config.", exitCode: .operationFailed))
        }
        if edited == editorInput {
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: .object(["changed": .bool(false)]), text: "No changes made."))
        }
        do {
            let newRev = try ConfigLoader.saveValidatedRawData(edited, expectedRevision: originalRev)
            if !req.globals.standalone,
               let handshake = try? sendIPC(IPCRequest(method: "handshake"), paths: paths, timeout: 2),
               handshake.ok, let data = handshake.data,
               validateEnvironmentOverrides(handshakeData: data, req: req) == nil,
               let resp = try? sendIPC(IPCRequest(method: "config.reload"), paths: paths, timeout: 2), resp.ok {
                return .success(CLICommandOutput(command: req.commandName, source: "app", data: .object(["changed": .bool(true), "revision": .string(newRev), "reloaded": .bool(true)]), text: "Saved and reloaded \(ConfigLoader.path)."))
            }
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: .object(["changed": .bool(true), "revision": .string(newRev), "reloaded": .bool(false)]), text: "Saved \(ConfigLoader.path)."))
        } catch {
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_config", message: "Config edit rejected: \(error.localizedDescription)", exitCode: .invalidArguments))
        }
    }

    private static func updateDefaults() -> UserDefaults {
        if Bundle.main.bundleIdentifier == "local.toki" {
            return .standard
        }
        return UserDefaults(suiteName: "local.toki") ?? .standard
    }

    private static func executeStandaloneUpdates(req: ParsedCLIRequest, confirmed: Bool, paths: RuntimePaths) async -> Result<CLICommandOutput, CLICommandFailure> {
        let defaults = updateDefaults()
        let currentChannel = UpdateChannel(rawValue: defaults.string(forKey: UpdateChecker.updateChannelDefaultsKey) ?? "") ?? .stable
        let automaticEnabled = defaults.object(forKey: UpdateChecker.automaticUpdatesDefaultsKey) as? Bool ?? true
        let brewInstall = BrewCask.installedCask(
            bundleURL: UpdateInstaller.installedAppURL(),
            caskroomBases: CLILinkManager.defaultCaskroomBases
        )

        switch req.commandPath {
        case ["update", "status"]:
            let data: JSONValue = .object([
                "installed_version": .string(UpdateChecker.installedVersion),
                "marketing_version": .string(appVersion),
                "channel": .string(currentChannel.rawValue),
                "automatic_updates": .bool(automaticEnabled),
                "brew_managed": .bool(brewInstall != nil),
                "brew_cask": brewInstall.map { .string($0.cask) } ?? .null
            ])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
        case ["update", "check"]:
            let targetChannel: UpdateChannel
            if let raw = req.flagValue("channel") {
                guard let parsed = UpdateChannel(rawValue: raw.lowercased()) else {
                    return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Channel must be stable or beta.", exitCode: .invalidArguments))
                }
                targetChannel = parsed
            } else {
                targetChannel = currentChannel
            }
            do {
                let check = try await ReleaseLookup.check(channel: targetChannel)
                let data: JSONValue = .object([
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
                return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: check.message))
            } catch {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "provider_unavailable", message: error.localizedDescription, exitCode: .operationFailed))
            }
        case ["update", "channel", "get"]:
            let data: JSONValue = .object([
                "channel": .string(currentChannel.rawValue),
                "brew_managed": .bool(brewInstall != nil),
                "brew_cask": brewInstall.map { .string($0.cask) } ?? .null
            ])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: currentChannel.rawValue, quietText: currentChannel.rawValue))
        case ["update", "channel", "set"]:
            guard let target = UpdateChannel(rawValue: req.positionals[0].lowercased()) else {
                return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Channel must be stable or beta.", exitCode: .invalidArguments))
            }
            if req.hasFlag("dry-run") {
                return .success(CLICommandOutput(
                    command: req.commandName,
                    source: "standalone",
                    data: .object([
                        "dry_run": .bool(true),
                        "current_channel": .string(currentChannel.rawValue),
                        "target_channel": .string(target.rawValue),
                        "brew_managed": .bool(brewInstall != nil),
                        "current_cask": brewInstall.map { .string($0.cask) } ?? .null,
                        "target_cask": brewInstall != nil ? .string(BrewCask.cask(for: target)) : .null
                    ]),
                    text: "Would set update channel to \(target.rawValue)."
                ))
            }
            if let brewInstall, brewInstall.cask != BrewCask.cask(for: target) {
                if req.hasFlag("launch") && !req.globals.standalone {
                    return await launchAppAndDispatch(req: req, background: true, confirmed: confirmed, paths: paths)
                }
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "app_required", message: "Switching a Homebrew cask install requires Toki.app. Start Toki or pass `--launch`.", exitCode: .unavailable))
            }
            guard let lock = try? InstanceLock.acquire(at: paths.lockURL, timeout: 3) else {
                return .failure(CLICommandFailure(command: req.commandName, code: "busy", message: "Could not acquire Toki lock.", exitCode: .preconditionFailed))
            }
            defer { lock.release() }
            defaults.set(target.rawValue, forKey: UpdateChecker.updateChannelDefaultsKey)
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: .object(["channel": .string(target.rawValue)]), text: "Update channel set to \(target.rawValue)."))
        case ["update", "automatic", "get"]:
            let data: JSONValue = .object(["automatic_updates": .bool(automaticEnabled), "channel": .string(currentChannel.rawValue)])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: automaticEnabled ? "on" : "off", quietText: automaticEnabled ? "on" : "off"))
        case ["update", "automatic", "set"]:
            let raw = req.positionals[0].lowercased()
            guard raw == "on" || raw == "off" || raw == "true" || raw == "false" else {
                return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Expected `on` or `off`.", exitCode: .invalidArguments))
            }
            let enabled = raw == "on" || raw == "true"
            if req.hasFlag("dry-run") {
                return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: .object(["dry_run": .bool(true), "automatic_updates": .bool(enabled)]), text: "Would set automatic updates to \(enabled ? "on" : "off")."))
            }
            guard let lock = try? InstanceLock.acquire(at: paths.lockURL, timeout: 3) else {
                return .failure(CLICommandFailure(command: req.commandName, code: "busy", message: "Could not acquire Toki lock.", exitCode: .preconditionFailed))
            }
            defer { lock.release() }
            defaults.set(enabled, forKey: UpdateChecker.automaticUpdatesDefaultsKey)
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: .object(["automatic_updates": .bool(enabled)]), text: "Automatic updates set to \(enabled ? "on" : "off")."))
        case ["update", "operation"]:
            let opID = req.positionals[0]
            UpdateOperationStore.reconcilePending(
                currentVersion: UpdateChecker.installedVersion,
                installedCask: brewInstall?.cask,
                currentChannel: currentChannel,
                at: paths.operationsURL
            )
            guard let rec = UpdateOperationStore.record(id: opID, at: paths.operationsURL) else {
                return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "not_found", message: "Update operation `\(opID)` not found.", exitCode: .notFound))
            }
            let data: JSONValue = .object([
                "id": .string(rec.id),
                "kind": .string(rec.kind),
                "from_version": .string(rec.fromVersion),
                "target_version": rec.targetVersion.map { .string($0) } ?? .null,
                "target_channel": rec.targetChannel.map { .string($0) } ?? .null,
                "status": .string(rec.status),
                "message": .string(rec.message),
                "created_at": .string(rec.createdAt),
                "updated_at": .string(rec.updatedAt)
            ])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: "Operation \(rec.id): \(rec.status) (\(rec.message))"))
        default:
            return .failure(CLICommandFailure(command: req.commandName, code: "invalid_arguments", message: "Unsupported update command.", exitCode: .invalidArguments))
        }
    }

    private static func executeCLIInstall(_ req: ParsedCLIRequest) -> Result<CLICommandOutput, CLICommandFailure> {
        do {
            let res = try CLILinkManager.install(binDir: req.flagValue("bin-dir"), dryRun: req.hasFlag("dry-run"))
            let data: JSONValue = .object([
                "link_path": .string(res.linkPath),
                "target_path": .string(res.targetPath),
                "status": .string(res.status),
                "path_hint": res.pathHint.map { .string($0) } ?? .null
            ])
            var text = "\(res.status): \(res.linkPath) -> \(res.targetPath)"
            if let hint = res.pathHint { text += "\n\(hint)" }
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: text))
        } catch {
            return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "write_failed", message: error.localizedDescription, exitCode: .operationFailed))
        }
    }

    private static func executeCLIUninstall(_ req: ParsedCLIRequest) -> Result<CLICommandOutput, CLICommandFailure> {
        do {
            let res = try CLILinkManager.uninstall(binDir: req.flagValue("bin-dir"), dryRun: req.hasFlag("dry-run"))
            let data: JSONValue = .object(["link_path": .string(res.linkPath), "status": .string(res.status)])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: "\(res.status): \(res.linkPath)"))
        } catch {
            return .failure(CLICommandFailure(command: req.commandName, source: "standalone", code: "write_failed", message: error.localizedDescription, exitCode: .operationFailed))
        }
    }

    private static func executeCLIDoctor(_ req: ParsedCLIRequest) -> Result<CLICommandOutput, CLICommandFailure> {
        let report = CLILinkManager.doctor()
        let links = report.candidates.map { c -> JSONValue in
            .object([
                "path": .string(c.linkPath),
                "exists": .bool(c.exists),
                "is_symlink": .bool(c.isSymlink),
                "target": c.targetPath.map { .string($0) } ?? .null,
                "target_exists": .bool(c.targetExists),
                "points_to_current": .bool(c.pointsToCurrentExecutable),
                "brew_owned": .bool(c.brewOwned)
            ])
        }
        let data: JSONValue = .object([
            "current_executable": .string(report.currentExecutable),
            "brew_cask": report.brewCask.map { .string($0) } ?? .null,
            "resolved_on_path": report.resolvedOnPATH.map { .string($0) } ?? .null,
            "shadowed_paths": .array(report.shadowedPaths.map { .string($0) }),
            "path_includes_local_bin": .bool(report.pathIncludesLocalBin),
            "links": .array(links)
        ])
        var lines = [
            "Executable: \(report.currentExecutable)",
            "Resolved on PATH: \(report.resolvedOnPATH ?? "none")",
            "Homebrew cask: \(report.brewCask ?? "none")"
        ]
        if !report.shadowedPaths.isEmpty {
            lines.append("Shadowed PATH entries: \(report.shadowedPaths.joined(separator: ", "))")
        }
        return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: lines.joined(separator: "\n")))
    }

    private static func executeStandaloneDoctor(_ req: ParsedCLIRequest) -> Result<CLICommandOutput, CLICommandFailure> {
        let cliDoctor = CLILinkManager.doctor()
        let configValid: Bool
        let configError: String?
        do {
            _ = try ConfigLoader.loadReadOnly()
            configValid = true
            configError = nil
        } catch {
            configValid = false
            configError = error.localizedDescription
        }
        let data: JSONValue = .object([
            "app_running": .bool(false),
            "app_version": .string(UpdateChecker.installedVersion),
            "ipc_ready": .bool(false),
            "config_path": .string(ConfigLoader.path),
            "config_valid": .bool(configValid),
            "config_error": configError.map { .string($0) } ?? .null,
            "cli_resolved_on_path": cliDoctor.resolvedOnPATH.map { .string($0) } ?? .null,
            "cli_shadowed_paths": .array(cliDoctor.shadowedPaths.map { .string($0) }),
            "brew_cask": cliDoctor.brewCask.map { .string($0) } ?? .null
        ])
        return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: formatOutputText(for: req, data: data)))
    }

    private static func executeLogs(_ req: ParsedCLIRequest) -> Result<CLICommandOutput, CLICommandFailure> {
        let logURL = DiagnosticLogger.shared.currentLogURL
        if req.hasFlag("path") {
            let data: JSONValue = .object(["path": .string(logURL.path)])
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: logURL.path, quietText: logURL.path))
        }
        let tailCount = min(max(req.flagValue("tail").flatMap(Int.init) ?? 50, 1), 1000)
        guard FileManager.default.fileExists(atPath: logURL.path),
              let contents = try? String(contentsOf: logURL, encoding: .utf8) else {
            return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: .object(["path": .string(logURL.path), "lines": .array([])]), text: "No diagnostic logs yet at \(logURL.path)."))
        }
        let allLines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
        let tailed = Array(allLines.suffix(tailCount))
        let data: JSONValue = .object(["path": .string(logURL.path), "lines": .array(tailed.map { .string($0) })])
        return .success(CLICommandOutput(command: req.commandName, source: "standalone", data: data, text: tailed.joined(separator: "\n")))
    }

    // MARK: - Formatting

    private static func formatQuietText(for req: ParsedCLIRequest, data: JSONValue) -> String? {
        switch req.commandPath {
        case ["remote", "url"]: return data["url"]?.stringValue
        case ["remote", "pairing-code"]: return data["pairing_code"]?.stringValue
        case ["prefs", "get"]: return data["value"].map(formatScalar)
        case ["config", "get"]: return data["value"].map(formatScalar)
        case ["update", "channel", "get"]: return data["channel"]?.stringValue
        case ["update", "automatic", "get"]: return (data["automatic_updates"]?.boolValue == true) ? "on" : "off"
        default: return nil
        }
    }

    private static func formatOutputText(for req: ParsedCLIRequest, data: JSONValue) -> String {
        switch req.commandPath {
        case ["status"]:
            return CLISerializers.formatStatusText(data)
        case ["usage"]:
            return CLISerializers.formatUsageText(accounts: data["accounts"]?.arrayValue ?? [])
        case ["resets", "list"]:
            return CLISerializers.formatResetsText(accounts: data["accounts"]?.arrayValue ?? [])
        case ["agents", "list"], ["agents", "attention"]:
            return CLISerializers.formatAgentsText(agents: data["agents"]?.arrayValue ?? [])
        case ["remote", "url"]:
            return data["url"]?.stringValue ?? "No Remote Control URL available."
        case ["remote", "pairing-code"]:
            let code = data["pairing_code"]?.stringValue ?? ""
            let exp = data["expires_at"]?.stringValue.map { " (expires \($0))" } ?? ""
            return "\(code)\(exp)"
        case ["config", "show"]:
            if let cfg = data["config"], let bytes = try? ConfigDocument.encodePretty(cfg), let str = String(data: bytes, encoding: .utf8) {
                return str
            }
            return CLIOutputRenderer.encodeJSON(data, pretty: true)
        case ["config", "get"]:
            return data["value"].map(formatScalar) ?? "null"
        case ["prefs", "get"]:
            let k = data["key"]?.stringValue ?? ""
            let v = data["value"].map(formatScalar) ?? "null"
            return "\(k) = \(v)"
        default:
            return CLIOutputRenderer.encodeJSON(data, pretty: true)
        }
    }

    private static func formatScalar(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return "\(i)"
        case .double(let d): return "\(d)"
        case .string(let s): return s
        case .array, .object: return CLIOutputRenderer.encodeJSON(value, pretty: true)
        }
    }
}
