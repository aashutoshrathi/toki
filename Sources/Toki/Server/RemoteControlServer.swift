import AppKit
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import Foundation

@MainActor
final class RemoteControlServer: ObservableObject {
    static let shared = RemoteControlServer()
    static let hostedRemoteControlOrigin = "https://rc.toki.aashutosh.dev"
    nonisolated static let companionPort = 8765
    nonisolated static let defaultTailscaleHTTPSPort = 8766
    nonisolated static let tailscaleHTTPSPortRange = 1...65_535

    enum HostMode: String, CaseIterable, Identifiable {
        case tailscale
        case tunnel
        case localNetwork
        case localhost
        case custom

        var id: String { rawValue }

        var label: String {
            switch self {
            case .localhost: return "Localhost"
            case .localNetwork: return "Local network"
            case .tailscale: return "Tailscale (Recommended)"
            case .tunnel: return "Cloudflare Tunnel (public)"
            case .custom: return "Custom"
            }
        }
    }

    enum CompanionAppMode: String, CaseIterable, Identifiable {
        case sameHost
        case localhost
        case localNetwork
        case hosted

        var id: String { rawValue }

        var label: String {
            switch self {
            case .sameHost: return "Same as host (Recommended)"
            case .localhost: return "Local"
            case .localNetwork: return "Local network"
            case .hosted: return "Toki RC (hosted)"
            }
        }
    }

    enum SessionLifetime: Int, CaseIterable, Identifiable {
        case oneHour = 3_600
        case twelveHours = 43_200
        case oneDay = 86_400
        case twoDays = 172_800

        var id: Int { rawValue }

        var label: String {
            switch self {
            case .oneHour: return "1 hour"
            case .twelveHours: return "12 hours (Recommended)"
            case .oneDay: return "1 day"
            case .twoDays: return "2 days"
            }
        }
    }

    // A phone that has passed pairing. Toki learns about these over the server's stdout rather
    // than an HTTP endpoint, so one paired phone can neither enumerate the others nor revoke them.
    struct PairedDevice: Identifiable, Equatable, Decodable {
        let id: String
        let name: String
        let ip: String
        // True when `ip` is the proxy that fronted the request rather than the device itself,
        // which is what `tailscale serve` and `cloudflared` look like from here.
        let proxied: Bool
        let paired: Date
        let seen: Date
        let expires: Date

        private enum CodingKeys: String, CodingKey {
            case id, name, ip, proxied, paired, seen, expires
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            name = try container.decode(String.self, forKey: .name)
            ip = try container.decode(String.self, forKey: .ip)
            proxied = try container.decode(Bool.self, forKey: .proxied)
            paired = Date(timeIntervalSince1970: try container.decode(Double.self, forKey: .paired))
            seen = Date(timeIntervalSince1970: try container.decode(Double.self, forKey: .seen))
            expires = Date(timeIntervalSince1970: try container.decode(Double.self, forKey: .expires))
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var isStarting = false
    @Published private(set) var isListening = false
    @Published private(set) var pairedDevices: [PairedDevice] = []
    @Published private(set) var token: String?
    @Published private(set) var pairingCode: String?
    @Published private(set) var pairingCodeExpiresAt: Date?
    static let pairingCodeTTL: TimeInterval = 2 * 60
    @Published private(set) var lastError: String?
    @Published private(set) var tailscaleDNSName: String?
    @Published private(set) var serveState: ServeState?

    /// nil while unknown, which includes a status that could not be read.
    var tailscaleServeReady: Bool? {
        switch serveState {
        case .ready: return true
        case .conflict, .notServing: return false
        case .unreadable, nil: return nil
        }
    }

    var serveStatusProblem: String? {
        if case let .unreadable(reason) = serveState { return reason }
        return nil
    }
    /// True when the selected HTTPS port already serves a different app, so auto-serve is suppressed.
    var tailscaleServeConflict: Bool { serveState == .conflict }
    @Published private(set) var tailscaleStatusDiagnostic: String?
    @Published private(set) var isEnablingServe = false
    @Published private(set) var serveSetupFailure: ServeSetupFailure?
    /// nil until the first status check; false means no runnable `tailscale` was found.
    @Published private(set) var tailscaleCLIAvailable: Bool?
    // Enabled once per running server, so a refusal is reported once, not retried every poll.
    private var didAttemptAutoServe = false
    /// Why Toki declined to run `tailscale serve` itself, when it did.
    @Published private(set) var autoServeSkipped: String?
    @Published private(set) var tunnelHost: String?
    @Published private(set) var isStartingTunnel = false
    @Published private(set) var tunnelError: String?

    struct TailscaleStatusSnapshot: Sendable {
        let name: String?
        let diagnostic: String?
        let cliAvailable: Bool
        let serveState: ServeState
        let serveHost: String?
    }

    typealias TailscaleStatusReader = @MainActor (Int) async -> TailscaleStatusSnapshot
    typealias TailscaleServeRunner = @MainActor (Int) async -> ServeSetupFailure?
    typealias CompanionProcessFactory = @MainActor (URL, [String], [String: String]) throws -> Process
    typealias TunnelProcessFactory = @MainActor (URL, [String]) throws -> Process
    typealias ProcessExitWaiter = @MainActor (Process, @escaping @MainActor (Process) -> Void) -> Void
    typealias CallbackDispatcher = @Sendable (@escaping @Sendable @MainActor () -> Void) -> Void
    private let tailscaleStatusReader: TailscaleStatusReader
    private let tailscaleServeRunner: TailscaleServeRunner
    private let userDefaults: UserDefaults
    private let companionProcessFactory: CompanionProcessFactory?
    private let tunnelProcessFactory: TunnelProcessFactory?
    private let processExitWaiter: ProcessExitWaiter
    nonisolated let callbackDispatcher: CallbackDispatcher
    private var tailscaleRefreshTask: Task<Void, Never>?
    private var tailscaleRefreshGeneration = 0
    private var tailscaleRefreshHasStarted = false
    private var tailscaleRecheckAfterCurrent = false
    private var tailscaleConfigurationGeneration = 0
    private var tailscaleServeEnableTask: Task<Void, Never>?

    private var suppressHostModeRestart = false
    private var pendingRevokes: [String: CheckedContinuation<Bool, Never>] = [:]
    private var companionGeneration = 0

    @Published var hostMode: HostMode = .localhost {
        didSet {
            guard hostMode != oldValue else { return }
            if hostMode == .tailscale {
                refreshTailscaleStatus()
            }
            if oldValue == .tunnel {
                stopTunnel()
            }
            if isRunning && !suppressHostModeRestart {
                restart()
            }
        }
    }
    @Published var customHost = ""
    // A Tailscale DNS name typed by hand when `tailscale status` can't be read (e.g. the CLI
    // isn't installed). Persisted per device so it survives relaunches; the name is stable per Mac.
    private static let manualHostKey = "toki.remoteControl.manualTailscaleHost"
    @Published var manualTailscaleHost = "" {
        didSet { userDefaults.set(manualTailscaleHost, forKey: Self.manualHostKey) }
    }
    @Published var companionAppMode: CompanionAppMode = .sameHost
    @Published var sessionLifetime: SessionLifetime = .twelveHours
    @Published private(set) var tailscaleHTTPSPort: Int {
        didSet {
            guard tailscaleHTTPSPort != oldValue else { return }
            tailscaleConfigurationGeneration &+= 1
            tailscaleServeEnableTask?.cancel()
            tailscaleServeEnableTask = nil
            isEnablingServe = false
            serveState = nil
            serveSetupFailure = nil
            autoServeSkipped = nil
            didAttemptAutoServe = false
            tailscaleRefreshGeneration &+= 1
            tailscaleRefreshTask?.cancel()
            tailscaleRefreshTask = nil
            tailscaleRefreshHasStarted = false
            tailscaleRecheckAfterCurrent = false
            userDefaults.set(tailscaleHTTPSPort, forKey: Self.tailscaleHTTPSPortKey)
            if isRunning, hostMode == .tailscale || companionAppMode == .hosted {
                refreshTailscaleStatus()
            }
        }
    }

    let port = companionPort

    private static let tailscaleHTTPSPortKey = "toki.remoteControl.tailscaleHTTPSPort"
    private var process: Process?
    private var retiringProcess: Process?
    private var inputPipe: Pipe?
    private var snapshotHeartbeatTimer: Timer?
    // Last payload actually written to the companion, per snapshot kind, so an
    // unchanged republish can be skipped. See SnapshotSendPolicy.
    private var lastSentAgentSnapshot: (data: Data, at: Date)?
    private var lastSentUsageSnapshot: (data: Data, at: Date)?
    private var outputBuffer = ""
    private var activeAgents: [ActiveAgent] = []
    private var usageSnapshots: [AccountSnapshot] = []
    private var usagePreferences = AppPreferences()
    private var tunnelProcess: Process?
    var onResetRequest: ((String) -> Void)?
    var onOpenRequest: ((Int32) -> Void)?
    var onRefreshAgentsRequest: (() -> Void)?

    private convenience init() {
        self.init(tailscaleStatusReader: { port in
            await Task.detached(priority: .utility) {
                let status = Self.readTailscaleStatus()
                let serve = Self.readTailscaleServe(port: port)
                return TailscaleStatusSnapshot(
                    name: status.name,
                    diagnostic: status.diagnostic,
                    cliAvailable: status.cliAvailable,
                    serveState: serve.state,
                    serveHost: serve.host
                )
            }.value
        }, refreshOnInit: true)
    }

    init(
        tailscaleStatusReader: @escaping TailscaleStatusReader,
        refreshOnInit: Bool = false,
        companionProcessFactory: CompanionProcessFactory? = nil,
        tunnelProcessFactory: TunnelProcessFactory? = nil,
        processExitWaiter: ProcessExitWaiter? = nil,
        callbackDispatcher: CallbackDispatcher? = nil,
        userDefaults: UserDefaults = .standard,
        tailscaleServeRunner: TailscaleServeRunner? = nil
    ) {
        self.userDefaults = userDefaults
        let savedHTTPSPort = userDefaults.integer(forKey: Self.tailscaleHTTPSPortKey)
        let selectedHTTPSPort = Self.validatedTailscaleHTTPSPort(savedHTTPSPort)
        if userDefaults.object(forKey: Self.tailscaleHTTPSPortKey) != nil,
           selectedHTTPSPort != savedHTTPSPort {
            userDefaults.set(Self.defaultTailscaleHTTPSPort, forKey: Self.tailscaleHTTPSPortKey)
        }
        _tailscaleHTTPSPort = Published(initialValue: selectedHTTPSPort)
        _manualTailscaleHost = Published(initialValue: userDefaults.string(forKey: Self.manualHostKey) ?? "")
        self.tailscaleStatusReader = tailscaleStatusReader
        self.tailscaleServeRunner = tailscaleServeRunner ?? { port in
            await Task.detached(priority: .userInitiated) {
                Self.runTailscaleServe(port: port)
            }.value
        }
        self.companionProcessFactory = companionProcessFactory
        self.tunnelProcessFactory = tunnelProcessFactory
        self.processExitWaiter = processExitWaiter ?? { process, completion in
            Task.detached {
                process.waitUntilExit()
                await completion(process)
            }
        }
        self.callbackDispatcher = callbackDispatcher ?? { work in
            Task { @MainActor in work() }
        }
        hostMode = Self.preferredHostMode(
            tailscaleAvailable: Self.tailscaleIP() != nil,
            localNetworkAvailable: Self.localNetworkIP() != nil
        )
        if refreshOnInit {
            refreshTailscaleStatus()
        }
    }

    nonisolated static func isValidTailscaleHTTPSPort(_ port: Int) -> Bool {
        tailscaleHTTPSPortRange.contains(port) && port != companionPort
    }

    nonisolated static func validatedTailscaleHTTPSPort(_ port: Int) -> Int {
        isValidTailscaleHTTPSPort(port) ? port : defaultTailscaleHTTPSPort
    }

    nonisolated static func tailscaleHTTPSPortValidationMessage(_ port: Int) -> String? {
        if port == companionPort {
            return "Use a different port from the local server (8765)."
        }
        guard tailscaleHTTPSPortRange.contains(port) else {
            return "Use a port from 1 to 65535."
        }
        return nil
    }

    @discardableResult
    func setTailscaleHTTPSPort(_ port: Int) -> Bool {
        guard !isEnablingServe, Self.isValidTailscaleHTTPSPort(port) else { return false }
        tailscaleHTTPSPort = port
        return true
    }

    var host: String? {
        switch hostMode {
        case .localhost:
            return "localhost"
        case .localNetwork:
            return Self.localNetworkIP()
        case .tailscale:
            if let tailscaleDNSName { return tailscaleDNSName }
            let manual = manualTailscaleHost.trimmingCharacters(in: .whitespacesAndNewlines)
            return manual.isEmpty ? nil : manual
        case .tunnel:
            return tunnelHost
        case .custom:
            let trimmed = customHost.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    var availableHostModes: [HostMode] {
        Self.orderedHostModes(
            tailscaleAvailable: Self.tailscaleIP() != nil || tailscaleDNSName != nil,
            cloudflaredAvailable: Self.cloudflaredExecutable() != nil
        )
    }

    // Ordered by how much they expose. A Cloudflare quick tunnel puts this Mac behind an address
    // anyone on the internet can reach, so it sits last rather than first: it is the fallback for
    // someone who cannot run Tailscale, not the shape to reach for.
    static func orderedHostModes(
        tailscaleAvailable: Bool,
        cloudflaredAvailable: Bool = false
    ) -> [HostMode] {
        var modes: [HostMode] = [.localNetwork, .localhost, .custom]
        if tailscaleAvailable { modes.insert(.tailscale, at: 0) }
        if cloudflaredAvailable { modes.append(.tunnel) }
        return modes
    }

    static func preferredHostMode(
        tailscaleAvailable: Bool,
        localNetworkAvailable: Bool
    ) -> HostMode {
        if tailscaleAvailable { return .tailscale }
        if localNetworkAvailable { return .localNetwork }
        return .localhost
    }

    var connectURL: String? {
        guard isRunning, let token else { return nil }
        return Self.makeConnectURL(
            companionAppMode: companionAppMode,
            hostMode: hostMode,
            host: host,
            localNetworkHost: Self.localNetworkIP(),
            tailscaleIP: Self.tailscaleIP(),
            token: token,
            port: port,
            tailscaleHTTPSPort: tailscaleHTTPSPort
        )
    }

    static func makeConnectURL(
        companionAppMode: CompanionAppMode,
        hostMode: HostMode,
        host: String?,
        localNetworkHost: String?,
        tailscaleIP: String? = nil,
        token: String,
        port: Int,
        tailscaleHTTPSPort: Int = RemoteControlServer.defaultTailscaleHTTPSPort
    ) -> String? {
        switch companionAppMode {
        case .sameHost:
            if let host {
                let isHTTPSHost = hostMode == .tailscale || hostMode == .tunnel
                let connectPort: Int?
                if hostMode == .tailscale {
                    connectPort = tailscaleHTTPSPort
                } else if isHTTPSHost {
                    connectPort = nil
                } else {
                    connectPort = port
                }
                return directConnectURL(
                    host: host,
                    scheme: isHTTPSHost ? "https" : "http",
                    port: connectPort,
                    token: token
                )
            }
            if hostMode == .tailscale {
                return tailscaleDirectURL(ip: tailscaleIP, port: port, token: token)
            }
            return nil
        case .localhost:
            return directConnectURL(host: "localhost", scheme: "http", port: port, token: token)
        case .localNetwork:
            guard let localNetworkHost else { return nil }
            return directConnectURL(host: localNetworkHost, scheme: "http", port: port, token: token)
        case .hosted:
            if let host, isTailscaleDNSHost(host) {
                var parameters = URLComponents()
                parameters.queryItems = [
                    URLQueryItem(name: "host", value: "\(host):\(tailscaleHTTPSPort)"),
                    URLQueryItem(name: "token", value: token)
                ]

                var components = URLComponents(string: Self.hostedRemoteControlOrigin)
                components?.path = "/"
                components?.percentEncodedFragment = parameters.percentEncodedQuery
                return components?.url?.absoluteString
            }
            if Self.reach(for: hostMode).bind == "0.0.0.0" {
                return tailscaleDirectURL(ip: tailscaleIP, port: port, token: token)
            }
            return nil
        }
    }

    // Fallback for when the MagicDNS name can't be read: the server binds 0.0.0.0, so a phone on
    // the tailnet can still reach it directly at the 100.x address over HTTP.
    private static func tailscaleDirectURL(ip: String?, port: Int, token: String) -> String? {
        guard let ip else { return nil }
        return directConnectURL(host: ip, scheme: "http", port: port, token: token)
    }

    private static func directConnectURL(
        host: String,
        scheme: String,
        port: Int?,
        token: String
    ) -> String? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        components.path = "/"
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        return components.url?.absoluteString
    }

    func toggle() {
        (isRunning || isStarting) ? stop() : start()
    }

    /// Relaunch so a changed setting takes effect, without racing the old process for the port.
    ///
    /// stop() only sends SIGTERM, so starting straight afterwards can bind port 8765 while the old
    /// server still holds it and the replacement exits with EADDRINUSE. stop() therefore records
    /// the start intent, and its exit waiter launches the replacement once the old process is gone.
    func restart() {
        stop()
        start()
    }

    // Bundle.main holds the script in a packaged .app; `swift run` instead drops resources in an
    // SPM bundle beside the executable (same fallback SVGLogoAsset uses), so check both.
    private static func serverScriptURL() -> URL? {
        if let url = Bundle.main.url(forResource: "toki_remote", withExtension: "py") { return url }
        let executableDir = Bundle.main.executableURL?.deletingLastPathComponent()
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("toki_remote.py"),
            executableDir?.appendingPathComponent("Toki_Toki.bundle/Contents/Resources/toki_remote.py"),
            executableDir?.appendingPathComponent("Toki_Toki.bundle/toki_remote.py")
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    // How far the server should be reachable, derived from the Host setting.
    //
    // `bind` is only the first gate and cannot express every mode on its own: with Tailscale the
    // same port has to answer `tailscale serve` over loopback and a phone at the 100.x address,
    // and one bind() covers neither pair. `access` is the peer check the server applies per
    // connection, and it is what keeps a port bound to 0.0.0.0 from being open to the coffee-shop
    // Wi-Fi the Mac also happens to be on.
    static func reach(for hostMode: HostMode) -> (bind: String, access: String) {
        switch hostMode {
        case .localhost:
            return ("127.0.0.1", "loopback")
        case .tunnel:
            // cloudflared runs on this Mac and dials 127.0.0.1, so nothing else needs the port.
            // Its own policy rather than loopback's: this is the one mode where a relay carrying
            // someone in from the public internet is the intended behaviour, not a breach of it.
            return ("127.0.0.1", "tunnel")
        case .tailscale:
            return ("0.0.0.0", "tailnet")
        case .localNetwork:
            return ("0.0.0.0", "private")
        case .custom:
            // The user named a host we can't classify, so we can't narrow this for them.
            return ("0.0.0.0", "any")
        }
    }

    // Extra Host header values to answer to. Everything Toki hands out itself (loopback, literal
    // IPs, .ts.net, .trycloudflare.com) the server already accepts; only a custom host is unknown
    // to it, and it has to be named or the anti-rebinding check would reject the user's own link.
    static func allowedHostArguments(for hostMode: HostMode, customHost: String) -> [String] {
        guard hostMode == .custom else { return [] }
        let trimmed = customHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return ["--allow-host", trimmed]
    }

    func start() {
        guard !isRunning else { return }
        isStarting = true
        guard retiringProcess == nil else { return }
        launchCompanionProcess()
    }

    private func launchCompanionProcess() {
        guard retiringProcess == nil else { return }
        lastError = nil
        isListening = false
        companionGeneration &+= 1
        token = nil
        pairingCode = nil
        pairingCodeExpiresAt = nil
        pairedDevices = []
        outputBuffer = ""

        let script = Self.serverScriptURL()
        if companionProcessFactory == nil, script == nil {
            lastError = "The companion server script is missing from the app bundle."
            isStarting = false
            return
        }
        let scriptURL = script ?? URL(fileURLWithPath: "/toki_remote.py")

        if hostMode == .custom,
           customHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            isStarting = false
            lastError = "Enter a hostname or IP before starting Remote Control in Custom mode."
            return
        }

        let reach = Self.reach(for: hostMode)
        let arguments = [
            "python3", "-u", scriptURL.path,
            "--port", "\(port)",
            "--bind", reach.bind,
            "--access", reach.access,
            "--session-ttl", "\(sessionLifetime.rawValue)",
            "--agent-snapshot-stdin",
            "--no-qr"
        ] + Self.allowedHostArguments(for: hostMode, customHost: customHost)
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"

        let task: Process
        do {
            if let companionProcessFactory {
                task = try companionProcessFactory(scriptURL, arguments, environment)
            } else {
                let productionTask = Process()
                productionTask.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                productionTask.arguments = arguments
                productionTask.environment = environment
                task = productionTask
            }
        } catch {
            isStarting = false
            lastError = "Could not launch Python 3. Install it (xcode-select --install) and try again."
            return
        }

        let output = Pipe()
        let errorPipe = Pipe()
        let input = Pipe()
        task.standardInput = input
        task.standardOutput = output
        task.standardError = errorPipe
        output.fileHandleForReading.readabilityHandler = { [weak self, weak task] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8),
                  let dispatcher = self?.callbackDispatcher else { return }
            dispatcher { [weak self, weak task] in
                guard let self, let task, self.process === task else { return }
                self.parseOutput(text)
            }
        }
        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    DiagnosticLogger.shared.record(.warning, component: "remote", code: "server_stderr", detail: String(trimmed.prefix(240)))
                }
            }
        }
        task.terminationHandler = { [weak self, weak task] proc in
            let status = proc.terminationStatus
            (proc.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
            (proc.standardError as? Pipe)?.fileHandleForReading.readabilityHandler = nil
            guard let dispatcher = self?.callbackDispatcher else { return }
            dispatcher { [weak self, weak task] in
                guard let self, let task, self.process === task, proc === task else { return }
                self.handleTermination(from: task, status: status)
            }
        }

        process = task
        do {
            try task.run()
        } catch {
            task.terminationHandler = nil
            output.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            process = nil
            isStarting = false
            lastError = "Could not launch Python 3. Install it (xcode-select --install) and try again."
            return
        }

        startSnapshotPublishing(to: input)
        isStarting = false
        isRunning = true
        // A fresh server is a fresh chance to front it with HTTPS, including after a host change
        // that made Tailscale the route.
        didAttemptAutoServe = false
        serveSetupFailure = nil
        refreshTailscaleStatus()
        if hostMode == .tunnel { startTunnel() }
    }

    func stop() {
        isStarting = false
        tailscaleServeEnableTask?.cancel()
        tailscaleServeEnableTask = nil
        isEnablingServe = false
        stopTunnel()
        guard let task = process else { return }
        task.terminationHandler = nil
        (task.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        (task.standardError as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        process = nil
        stopSnapshotPublishing()
        isRunning = false
        isListening = false
        failAllPendingRevokes()
        token = nil
        pairingCode = nil
        pairingCodeExpiresAt = nil
        pairedDevices = []
        outputBuffer = ""
        retiringProcess = task
        if task.isRunning {
            task.terminate()
        }
        processExitWaiter(task) { [weak self, weak task] finishedProcess in
            guard let self, let task, finishedProcess === task,
                  self.retiringProcess === task else { return }
            self.retiringProcess = nil
            if self.isStarting {
                self.launchCompanionProcess()
            }
        }
    }

    func updateActiveAgents(_ agents: [ActiveAgent]) {
        activeAgents = agents
        sendActiveAgentSnapshot()
    }

    @discardableResult
    func startSnapshotPublishing(to pipe: Pipe) -> Timer {
        snapshotHeartbeatTimer?.invalidate()
        snapshotHeartbeatTimer = nil
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        inputPipe = pipe
        lastSentAgentSnapshot = nil
        lastSentUsageSnapshot = nil
        sendActiveAgentSnapshot()
        sendUsageSnapshot()

        // The companion expires both snapshots after 90 seconds, even when nothing changes.
        // The heartbeat forces the send: the dedupe exists to drop scan-driven republishes
        // whose payload did not change, not to let the companion's copy expire.
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sendActiveAgentSnapshot(force: true)
                self?.sendUsageSnapshot(force: true)
            }
        }
        // The companion expires snapshots after 90 seconds; a few seconds of
        // slack still lands two heartbeats inside that window.
        timer.tolerance = TimerCoalescing.tolerance(forInterval: 30)
        RunLoop.main.add(timer, forMode: .common)
        snapshotHeartbeatTimer = timer
        return timer
    }

    func stopSnapshotPublishing() {
        snapshotHeartbeatTimer?.invalidate()
        snapshotHeartbeatTimer = nil
        inputPipe = nil
        lastSentAgentSnapshot = nil
        lastSentUsageSnapshot = nil
    }

    func updateUsage(_ snapshots: [AccountSnapshot]) {
        usageSnapshots = snapshots
        sendUsageSnapshot()
    }

    func updatePreferences(_ preferences: AppPreferences) {
        usagePreferences = preferences
        sendUsageSnapshot()
    }

    /// The phone gets the same numbers the menu bar shows, not a second source of truth.
    nonisolated static func usagePayload(from snapshots: [AccountSnapshot], preferences: AppPreferences, now: Date) -> [[String: Any]] {
        snapshots.filter { !$0.isAgentDetectionOnly }.map { snapshot in
            var entry: [String: Any] = [
                "id": snapshot.id,
                "name": snapshot.name,
                "provider": snapshot.provider.rawValue,
                "primary": snapshot.primary,
                "error": snapshot.isError
            ]
            // No quota API means no ratio; a placeholder would draw a bar for a number nobody has.
            if let remaining = snapshot.remainingRatio { entry["remaining"] = remaining }
            if !snapshot.subtitle.isEmpty { entry["detail"] = snapshot.subtitle }
            if let value = snapshot.menuBarValue { entry["value"] = value }
            if snapshot.resetCreditsAvailable > 0 {
                entry["resets"] = snapshot.resetCreditsAvailable
                if let expiry = snapshot.resetCreditExpiry {
                    entry["resetExpiry"] = ISO8601DateFormatter().string(from: expiry)
                }
            }
            let windows = snapshot.allWindows
            if !windows.isEmpty {
                entry["windows"] = windows.map { windowPayload($0, in: snapshot, preferences: preferences, now: now) }
            }
            return entry
        }
    }

    nonisolated private static func windowPayload(
        _ window: RateLimitWindow,
        in snapshot: AccountSnapshot,
        preferences: AppPreferences,
        now: Date
    ) -> [String: Any] {
        var entry: [String: Any] = ["label": window.label, "left": window.percentLeft]
        if let reset = compactResetDescription(window.resetHint) {
            entry["reset"] = reset
        }
        if let expectedRemaining = window.expectedRemainingRatio(at: now) {
            entry["pace"] = 1 - expectedRemaining
        }
        if let deviation = window.paceDeviation(at: now) {
            entry["deviation"] = deviation
        }
        if let autoReset = autoResetMarkerRatio(for: window, in: snapshot, preferences: preferences) {
            entry["autoReset"] = autoReset
            entry["autoResetMinHoursRemaining"] = preferences.autoResetWeeklyMinHoursRemaining
        }
        return entry
    }

    private func sendUsageSnapshot(force: Bool = false) {
        guard let inputPipe else { return }
        let usage = Self.usagePayload(from: usageSnapshots, preferences: usagePreferences, now: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: ["usage": usage], options: [.sortedKeys]) else {
            return
        }
        let now = Date()
        if !force {
            guard SnapshotSendPolicy.shouldSend(
                lastSent: lastSentUsageSnapshot?.data,
                lastSentAt: lastSentUsageSnapshot?.at,
                newData: data,
                now: now
            ) else { return }
        }
        var line = data
        line.append(0x0A)
        // Recorded only after the write lands, so a failed pipe write does
        // not suppress the retry as an unchanged duplicate. Note the dedupe
        // rarely triggers here: pace and deviation are computed from the
        // current time, so the payload changes on almost every send.
        if (try? inputPipe.fileHandleForWriting.write(contentsOf: line)) != nil {
            lastSentUsageSnapshot = (data, now)
        }
    }

    nonisolated static func remoteProviderName(for provider: Provider) -> String? {
        switch provider {
        case .codex:
            return "codex"
        case .claudeCode:
            return "claude"
        case .openCode:
            return "opencode"
        case .fx:
            return "fx"
        case .antigravity:
            return "antigravity"
        case .sarvamCode:
            return "sarvam"
        case .zed:
            return "zed"
        default:
            return nil
        }
    }

    nonisolated static func agentPayload(from agents: [ActiveAgent]) -> [[String: Any]] {
        agents.compactMap { agent -> [String: Any]? in
            guard let provider = remoteProviderName(for: agent.provider) else { return nil }
            var entry: [String: Any] = [
                "pid": agent.processID,
                "provider": provider,
                "cwd": agent.directory.map { $0 as Any } ?? NSNull(),
                "title": agent.title,
                "tty": agent.terminalTTY.map { $0 as Any } ?? NSNull(),
                "host": agent.hostApp.map { $0.bundleID as Any } ?? NSNull(),
                "hostName": agent.hostApp.map { $0.displayName as Any } ?? NSNull(),
                "session": agent.sessionPath.map { $0 as Any } ?? NSNull(),
                // A thread-store row has no process for the companion server to find in `ps`, so
                // it says so rather than being dropped as a PID that has gone away.
                "process": agent.origin == .process
            ]
            if let thread = agent.t3Thread, let url = thread.url {
                entry["t3"] = ["link": url.absoluteString, "mobile": thread.mobileOSes]
            }
            if let tmux = agent.tmuxRoute {
                // Agents inside tmux (including custom `-L`/`-S` servers) must route Remote Control
                // strictly to their tmux pane, never falling back to the outer terminal block.
                entry["tmux"] = ["socket": tmux.socket, "pane": tmux.paneID]
            } else {
                if let rexBlock = agent.rexBlock {
                    entry["rexBlock"] = rexBlock
                }
                if let rexServer = agent.rexServer {
                    entry["rexServer"] = rexServer
                }
            }
            return entry
        }
    }

    private func sendActiveAgentSnapshot(force: Bool = false) {
        guard let inputPipe else { return }
        let agents = Self.agentPayload(from: activeAgents)
        guard let data = try? JSONSerialization.data(withJSONObject: ["agents": agents], options: [.sortedKeys]) else {
            return
        }
        // Agent scans republish whenever runtime or memory moves, neither of
        // which is in this payload, so most of these encodes are identical to
        // the previous send and can be dropped until the heartbeat is due.
        let now = Date()
        if !force {
            guard SnapshotSendPolicy.shouldSend(
                lastSent: lastSentAgentSnapshot?.data,
                lastSentAt: lastSentAgentSnapshot?.at,
                newData: data,
                now: now
            ) else { return }
        }
        var line = data
        line.append(0x0A)
        if (try? inputPipe.fileHandleForWriting.write(contentsOf: line)) != nil {
            lastSentAgentSnapshot = (data, now)
        }
    }

    private func parseOutput(_ text: String) {
        outputBuffer += text
        if outputBuffer.count > 1_000_000 {
            outputBuffer.removeAll(keepingCapacity: false)
        }
        while let newline = outputBuffer.firstIndex(of: "\n") {
            let line = String(outputBuffer[..<newline])
            outputBuffer.removeSubrange(...newline)
            parseOutputLine(line)
        }
    }

    nonisolated static func parseResetLine(_ text: String) -> String? {
        guard text.hasPrefix("reset=") else { return nil }
        let accountID = String(text.dropFirst("reset=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return accountID.isEmpty ? nil : accountID
    }

    nonisolated static func parseOpenLine(_ text: String) -> Int32? {
        guard text.hasPrefix("open=") else { return nil }
        let value = text.dropFirst("open=".count).trimmingCharacters(in: .whitespacesAndNewlines)
        // A processless row (T3 Code, Zed) carries a negative synthetic id.
        let digits = value.hasPrefix("-") ? String(value.dropFirst()) : value
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let id = Int32(value), id != 0 else {
            return nil
        }
        return id
    }

    nonisolated static func parseRefreshAgentsLine(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines) == "refresh_agents=1"
    }

    nonisolated static func parseDeviceLine(_ text: String) -> [PairedDevice]? {
        guard text.hasPrefix("devices=") else { return nil }
        let payload = Data(text.dropFirst("devices=".count).utf8)
        struct Envelope: Decodable { let devices: [PairedDevice] }
        return try? JSONDecoder().decode(Envelope.self, from: payload).devices
    }

    struct RevokeResult: Decodable, Sendable, Equatable {
        let requestID: String
        let id: String
        let revoked: Bool

        enum CodingKeys: String, CodingKey {
            case requestID = "request_id"
            case id
            case revoked
        }
    }

    nonisolated static func parseListeningLine(_ text: String) -> Bool {
        text.hasPrefix("listening=")
    }

    nonisolated static func parseRevokeResultLine(_ text: String) -> RevokeResult? {
        guard text.hasPrefix("revoke_result=") else { return nil }
        let payload = Data(text.dropFirst("revoke_result=".count).utf8)
        return try? JSONDecoder().decode(RevokeResult.self, from: payload)
    }

    private func failAllPendingRevokes() {
        let pending = pendingRevokes
        pendingRevokes.removeAll()
        for (_, cont) in pending {
            cont.resume(returning: false)
        }
    }

    func startAndWait(timeout: TimeInterval = 8) async -> Bool {
        if !isRunning && !isStarting {
            start()
        }
        let deadline = Date().addingTimeInterval(max(0.5, timeout))
        while Date() < deadline {
            if isRunning && isListening && token != nil && pairingCode != nil {
                return true
            }
            if !isRunning && !isStarting && retiringProcess == nil && lastError != nil {
                return false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return isRunning && isListening && token != nil && pairingCode != nil
    }

    func stopAndWait(timeout: TimeInterval = 5) async -> Bool {
        stop()
        let deadline = Date().addingTimeInterval(max(0.5, timeout))
        while Date() < deadline {
            if !isRunning && !isStarting && retiringProcess == nil {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !isRunning && retiringProcess == nil
    }

    func restartAndWait(timeout: TimeInterval = 10) async -> Bool {
        let startGen = companionGeneration
        restart()
        let deadline = Date().addingTimeInterval(max(0.5, timeout))
        while Date() < deadline {
            if companionGeneration > startGen && isRunning && isListening && token != nil && pairingCode != nil {
                return true
            }
            if !isRunning && !isStarting && retiringProcess == nil && lastError != nil {
                return false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return companionGeneration > startGen && isRunning && isListening && token != nil && pairingCode != nil
    }

    func revokeDeviceAndWait(id: String, timeout: TimeInterval = 5) async -> Bool? {
        guard isRunning, let inputPipe else { return nil }
        let requestID = UUID().uuidString.lowercased()
        guard let data = try? JSONSerialization.data(withJSONObject: ["revoke": id, "request_id": requestID]),
              var line = String(data: data, encoding: .utf8) else {
            return false
        }
        line.append("\n")
        return await withCheckedContinuation { continuation in
            pendingRevokes[requestID] = continuation
            do {
                try inputPipe.fileHandleForWriting.write(contentsOf: Data(line.utf8))
            } catch {
                pendingRevokes.removeValue(forKey: requestID)
                continuation.resume(returning: false)
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self, let pending = self.pendingRevokes.removeValue(forKey: requestID) else { return }
                pending.resume(returning: false)
            }
        }
    }

    func applyConfiguration(
        hostMode newHostMode: HostMode?,
        customHost newCustomHost: String?,
        companionAppMode newCompanionMode: CompanionAppMode?,
        sessionLifetime newLifetime: SessionLifetime?,
        tailscaleHTTPSPort newPort: Int?,
        manualTailscaleHost newManualHost: String?,
        restartIfNeeded: Bool
    ) async -> (restarted: Bool, ready: Bool) {
        let needsRestart = isRunning && (
            (newHostMode != nil && newHostMode != hostMode)
            || (newCustomHost != nil && newCustomHost != customHost)
            || (newLifetime != nil && newLifetime != sessionLifetime)
        )
        suppressHostModeRestart = true
        if let newCustomHost { customHost = newCustomHost }
        if let newHostMode { hostMode = newHostMode }
        if let newCompanionMode { companionAppMode = newCompanionMode }
        if let newLifetime { sessionLifetime = newLifetime }
        if let newPort { _ = setTailscaleHTTPSPort(newPort) }
        if let newManualHost { manualTailscaleHost = newManualHost }
        suppressHostModeRestart = false

        if needsRestart && restartIfNeeded {
            let ready = await restartAndWait()
            return (true, ready)
        }
        return (false, isRunning)
    }

    /// End one device's session. Its next request fails auth and the phone returns to pairing.
    func revoke(_ device: PairedDevice) {
        guard isRunning, let inputPipe else { return }
        guard
            let data = try? JSONSerialization.data(withJSONObject: ["revoke": device.id]),
            var line = String(data: data, encoding: .utf8)
        else {
            return
        }
        line.append("\n")
        try? inputPipe.fileHandleForWriting.write(contentsOf: Data(line.utf8))
        // Drop it locally too, so the row disappears on the click rather than on the next publish.
        pairedDevices.removeAll { $0.id == device.id }
    }

    private func parseOutputLine(_ text: String) {
        if Self.parseListeningLine(text) {
            isListening = true
            return
        }
        if let ack = Self.parseRevokeResultLine(text) {
            if ack.revoked {
                pairedDevices.removeAll { $0.id == ack.id }
            }
            if let cont = pendingRevokes.removeValue(forKey: ack.requestID) {
                cont.resume(returning: ack.revoked)
            }
            return
        }
        if let devices = Self.parseDeviceLine(text) {
            pairedDevices = devices
            return
        }
        if let accountID = Self.parseResetLine(text) {
            onResetRequest?(accountID)
            return
        }
        if let pid = Self.parseOpenLine(text) {
            onOpenRequest?(pid)
            return
        }
        if Self.parseRefreshAgentsLine(text) {
            onRefreshAgentsRequest?()
            return
        }
        if token == nil, let range = text.range(of: "token=") {
            let value = text[range.upperBound...].prefix {
                $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-"
            }
            if !value.isEmpty { token = String(value) }
        }
        if let range = text.range(of: "pairing_code=") {
            let value = text[range.upperBound...].prefix { $0.isNumber }
            if value.count == 6 {
                pairingCode = String(value)
                pairingCodeExpiresAt = Date().addingTimeInterval(Self.pairingCodeTTL)
            }
        }
    }

    private func handleTermination(from task: Process, status: Int32) {
        guard process === task else { return }
        process = nil
        stopTunnel()
        stopSnapshotPublishing()
        isRunning = false
        isListening = false
        failAllPendingRevokes()
        token = nil
        pairingCode = nil
        pairingCodeExpiresAt = nil
        pairedDevices = []
        outputBuffer = ""
        if status != 0 {
            lastError = "The remote control server stopped (exit code \(status))."
        }
    }

    static func localNetworkIP() -> String? {
        let addresses = interfaceIPv4Addresses().filter { !isTailscaleAddress($0.ip) }
        if let en0 = addresses.first(where: { $0.name == "en0" }) { return en0.ip }
        return addresses.first?.ip
    }

    static func tailscaleIP() -> String? {
        interfaceIPv4Addresses().first { isTailscaleAddress($0.ip) }?.ip
    }

    nonisolated static func tailscaleJSONObject(from data: Data?) -> [String: Any]? {
        guard let data, !data.isEmpty else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: data), let root = object as? [String: Any] {
            return root
        }
        guard let brace = data.firstIndex(of: UInt8(ascii: "{")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data[brace...])) as? [String: Any]
    }

    nonisolated static func tailscaleDNSName(from statusData: Data) -> String? {
        guard
            let status = tailscaleJSONObject(from: statusData),
            let selfNode = status["Self"] as? [String: Any],
            let rawName = selfNode["DNSName"] as? String
        else {
            return nil
        }

        let name = rawName.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard isTailscaleDNSHost(name) else { return nil }
        return name
    }

    nonisolated static func rawSelfDNSName(from statusData: Data) -> String? {
        guard
            let status = tailscaleJSONObject(from: statusData),
            let selfNode = status["Self"] as? [String: Any]
        else {
            return nil
        }
        return selfNode["DNSName"] as? String
    }

    nonisolated static func isTailscaleDNSHost(_ host: String) -> Bool {
        !host.isEmpty && host.lowercased().hasSuffix(".ts.net")
    }

    nonisolated static func isUsableTailscaleHost(detected: String?, manual: String) -> Bool {
        if detected != nil { return true }
        return isTailscaleDNSHost(manual.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var hasUsableTailscaleHost: Bool {
        Self.isUsableTailscaleHost(detected: tailscaleDNSName, manual: manualTailscaleHost)
    }

    @discardableResult
    func refreshTailscaleStatus(recheckAfterCurrent: Bool = false) -> Task<Void, Never> {
        if let tailscaleRefreshTask, !tailscaleRefreshTask.isCancelled {
            if recheckAfterCurrent && tailscaleRefreshHasStarted {
                tailscaleRecheckAfterCurrent = true
            }
            return tailscaleRefreshTask
        }

        tailscaleRefreshGeneration &+= 1
        let generation = tailscaleRefreshGeneration
        let checkPort = tailscaleHTTPSPort
        let configurationGeneration = tailscaleConfigurationGeneration
        tailscaleRefreshHasStarted = false
        tailscaleRecheckAfterCurrent = false
        let task = Task {
            // A cancelled task can finish after its replacement; only the latest may publish or clean up.
            defer {
                if tailscaleRefreshGeneration == generation {
                    tailscaleRefreshTask = nil
                    tailscaleRefreshHasStarted = false
                    tailscaleRecheckAfterCurrent = false
                }
            }
            while !Task.isCancelled, tailscaleRefreshGeneration == generation {
                tailscaleRecheckAfterCurrent = false
                tailscaleRefreshHasStarted = true
                let result = await tailscaleStatusReader(checkPort)
                guard !Task.isCancelled,
                      tailscaleRefreshGeneration == generation,
                      tailscaleConfigurationGeneration == configurationGeneration,
                      tailscaleHTTPSPort == checkPort else { return }
                if tailscaleRecheckAfterCurrent { continue }
                if tailscaleStatusDiagnostic != result.diagnostic {
                    tailscaleStatusDiagnostic = result.diagnostic
                }
                if tailscaleCLIAvailable != result.cliAvailable {
                    tailscaleCLIAvailable = result.cliAvailable
                }
                if serveState != result.serveState {
                    serveState = result.serveState
                }
                // When status can't read the name, serve's own config names the same host, so use it.
                let name = result.name ?? result.serveHost
                if tailscaleDNSName != name {
                    tailscaleDNSName = name
                }
                enableTailscaleServeIfNeeded()
                return
            }
        }
        tailscaleRefreshTask = task
        return task
    }

    // Tailscale (or hosted) needs `tailscale serve` fronting the port for HTTPS, so Toki runs it.
    // An existing handler is left alone; Toki never replaces or removes another app's route.
    private func enableTailscaleServeIfNeeded() {
        guard isRunning, hostMode == .tailscale || companionAppMode == .hosted else { return }
        guard !didAttemptAutoServe else { return }
        // Only act when serve is definitively not running.
        guard tailscaleServeReady == false else { return }
        // Deliberate refusals, each explained in its own row.
        if tailscaleServeConflict {
            let message = "Something else already serves HTTPS on \(tailscaleHTTPSPort), so Toki left it alone."
            if autoServeSkipped != message { autoServeSkipped = message }
            return
        }
        if tailscaleCLIAvailable != true {
            let message = "Toki has no tailscale command to run."
            if autoServeSkipped != message { autoServeSkipped = message }
            return
        }
        if autoServeSkipped != nil { autoServeSkipped = nil }
        didAttemptAutoServe = true
        enableTailscaleServe()
    }

    private nonisolated static func tailscaleExecutable() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale",
            "/usr/bin/tailscale",
            "\(home)/.local/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        ]
        if let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: "/usr/bin/env")
    }

    private nonisolated static func tailscaleProcess(_ arguments: [String]) -> Process {
        let executable = tailscaleExecutable()
        let task = Process()
        task.executableURL = executable
        guard executable.lastPathComponent == "env" else {
            task.arguments = arguments
            return task
        }
        // Finder-launched apps inherit a bare PATH, so the `env` fallback needs the usual CLI
        // directories spelled out to find a `tailscale` that isn't at a known path.
        task.arguments = ["tailscale"] + arguments
        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(home)/.local/bin"
        task.environment = environment
        return task
    }

    struct TailscaleRun {
        let data: Data?
        let launched: Bool
        let exitCode: Int32
        let stderr: String
        /// Killed for taking too long. A GUI-app binary that is not a CLI hangs rather than
        /// failing, so this is one of the ways "no usable tailscale here" shows up.
        var timedOut = false

        // `launched` only says a process started, and the fallback launches `/usr/bin/env`, which
        // always exists - it then exits 127 when there is no `tailscale` for it to find. Neither
        // that nor a binary that hangs is a CLI Toki can drive.
        var foundCLI: Bool { launched && !timedOut && exitCode != 127 }
    }

    private nonisolated static func runTailscale(_ arguments: [String], timeout: TimeInterval = 6) -> TailscaleRun {
        let task = tailscaleProcess(arguments)
        // Redirect to temp files, not Pipes: a large tailnet's status JSON can exceed the pipe
        // buffer and block the child before it exits, which the timeout below would misread as a
        // hang. Files never block the writer.
        let tmp = FileManager.default.temporaryDirectory
        let outURL = tmp.appendingPathComponent("toki-ts-\(UUID().uuidString).out")
        let errURL = tmp.appendingPathComponent("toki-ts-\(UUID().uuidString).err")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        let outHandle = try? FileHandle(forWritingTo: outURL)
        let errHandle = try? FileHandle(forWritingTo: errURL)
        defer {
            try? outHandle?.close()
            try? errHandle?.close()
            try? FileManager.default.removeItem(at: outURL)
            try? FileManager.default.removeItem(at: errURL)
        }
        task.standardOutput = outHandle ?? FileHandle.nullDevice
        task.standardError = errHandle ?? FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            return TailscaleRun(data: nil, launched: false, exitCode: -1, stderr: "")
        }
        // Bound the wait so a hung `tailscale` (e.g. a GUI-app binary that doesn't act as a CLI)
        // can't block this worker forever and pile up under the periodic refresh.
        let deadline = Date().addingTimeInterval(timeout)
        while task.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if task.isRunning {
            task.terminate() // SIGTERM
            // Force-kill if it ignores SIGTERM, and reap it, so a hung tailscale can't survive and
            // let the periodic refresh accumulate stuck processes.
            let killDeadline = Date().addingTimeInterval(1)
            while task.isRunning, Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            task.waitUntilExit()
            DiagnosticLogger.shared.record(.warning, component: "tailscale", code: "command_timeout",
                                           detail: arguments.joined(separator: " "))
            return TailscaleRun(data: nil, launched: true, exitCode: -1,
                                stderr: "timed out after \(Int(timeout))s", timedOut: true)
        }
        try? outHandle?.close()
        try? errHandle?.close()
        let data = (try? Data(contentsOf: outURL)) ?? Data()
        let stderr = ((try? String(contentsOf: errURL, encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let code = task.terminationStatus
        if code != 0 {
            DiagnosticLogger.shared.record(.warning, component: "tailscale", code: "command_failed",
                                           detail: "\(arguments.joined(separator: " ")) exit=\(code) \(stderr)")
        }
        return TailscaleRun(data: code == 0 ? data : nil, launched: true, exitCode: code, stderr: stderr)
    }

    // Returns the MagicDNS name, or a short diagnostic explaining why it couldn't be read, plus
    // whether a `tailscale` CLI could be run at all - the Mac App Store build ships none, and
    // without one Toki can read nothing and enable nothing, which the UI has to say out loud.
    nonisolated static func readTailscaleStatus() -> (name: String?, diagnostic: String?, cliAvailable: Bool) {
        let run = runTailscale(["status", "--json"])
        guard let data = run.data else {
            guard run.foundCLI else {
                return (nil, "Couldn't run the tailscale command. Is Tailscale installed?", false)
            }
            let detail = run.stderr.isEmpty ? "exit code \(run.exitCode)" : run.stderr
            return (nil, "tailscale status failed: \(detail)", true)
        }
        if let name = tailscaleDNSName(from: data) {
            return (name, nil, true)
        }
        let diagnostic = statusDiagnostic(from: data)
        DiagnosticLogger.shared.record(.warning, component: "tailscale", code: "no_dns_name",
                                       detail: "\(diagnostic) raw=\(rawSelfDNSName(from: data) ?? "<absent>")")
        return (nil, diagnostic, true)
    }

    // The command ran but yielded no usable .ts.net name, so the settings hint has to point at the
    // right fix. "MagicDNS is off" is claimed only for a running node that really reports no name;
    // every other way of failing to read one says so instead of accusing a setting that may be on.
    nonisolated static func statusDiagnostic(from data: Data) -> String {
        guard let status = tailscaleJSONObject(from: data) else {
            return "Couldn't read Tailscale's status. Enter the host by hand."
        }
        if let backend = status["BackendState"] as? String, backend != "Running" {
            return "Tailscale isn't connected (state: \(backend)). Sign in, then try again."
        }
        guard
            let selfNode = status["Self"] as? [String: Any],
            let rawName = selfNode["DNSName"] as? String
        else {
            return "Tailscale didn't report a name for this Mac. Enter the host by hand."
        }
        let name = rawName.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if name.isEmpty || !name.contains(".") {
            return "Tailscale is connected but MagicDNS is off, so there's no .ts.net name. Turn on MagicDNS, or enter the host by hand."
        }
        return "Tailscale reports this Mac as \(name), which isn't a .ts.net name. Enter the host by hand."
    }

    nonisolated static func readTailscaleServe(port: Int) -> (state: ServeState, host: String?) {
        let run = runTailscale(["serve", "status", "--json"])
        guard run.foundCLI else {
            return (.unreadable("Toki couldn't run the tailscale command to check HTTPS."), nil)
        }
        return (serveState(from: run.data, port: port), servedTailscaleHost(from: run.data, port: port))
    }

    // Why `tailscale serve` refused, in words, plus the one command that clears it where there is
    // one. Every failure worth naming has a specific remedy; handing back raw stderr and "try
    // Terminal" leaves the user to work out which of them they hit.
    struct ServeSetupFailure: Equatable, Sendable {
        let message: String
        /// A command to run in Terminal that clears this particular refusal, when one exists.
        let remedy: String?
        /// True when the cause could not be identified.
        let isUnrecognized: Bool
    }

    // Run `tailscale serve` so the tailnet fronts our loopback port over HTTPS.
    func enableTailscaleServe() {
        guard !isEnablingServe else { return }
        isEnablingServe = true
        serveSetupFailure = nil
        let checkPort = tailscaleHTTPSPort
        let configurationGeneration = tailscaleConfigurationGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            let status = await self.tailscaleStatusReader(checkPort)
            guard !Task.isCancelled,
                  self.tailscaleConfigurationGeneration == configurationGeneration,
                  self.tailscaleHTTPSPort == checkPort else { return }

            if case let .unreadable(reason) = status.serveState {
                self.isEnablingServe = false
                self.serveSetupFailure = ServeSetupFailure(
                    message: reason,
                    remedy: nil,
                    isUnrecognized: false
                )
                return
            }
            if status.serveState == .conflict {
                self.isEnablingServe = false
                self.serveSetupFailure = ServeSetupFailure(
                    message: "Something else already serves HTTPS on \(checkPort), so Toki left it unchanged.",
                    remedy: nil,
                    isUnrecognized: false
                )
                return
            }
            if status.serveState == .ready {
                self.isEnablingServe = false
                self.refreshTailscaleStatus()
                return
            }
            guard status.cliAvailable else {
                self.isEnablingServe = false
                self.serveSetupFailure = Self.serveFailure(
                    launched: false,
                    exitCode: -1,
                    stderr: ""
                )
                return
            }

            let failure = await self.tailscaleServeRunner(checkPort)
            guard !Task.isCancelled,
                  self.tailscaleConfigurationGeneration == configurationGeneration,
                  self.tailscaleHTTPSPort == checkPort else { return }
            self.isEnablingServe = false
            if let failure {
                serveSetupFailure = failure
                DiagnosticLogger.shared.record(.warning, component: "tailscale", code: "serve_failed",
                                               detail: failure.message)
            } else {
                refreshTailscaleStatus(recheckAfterCurrent: true)
            }
        }
        tailscaleServeEnableTask = task
    }

    /// The command Toki runs, offered for copying when it has to be run by hand.
    var tailscaleServeCommand: String {
        "tailscale serve --bg --https=\(tailscaleHTTPSPort) http://127.0.0.1:\(port)"
    }

    // A cert can take a while to provision on first use, so this waits far longer than a status
    // read - but never indefinitely, since the UI is waiting on it.
    // nonisolated: the server is @MainActor, so its statics are too by default, and the serve
    // runner that reads this is deliberately off the main actor.
    private nonisolated static let serveTimeout: TimeInterval = 25

    // Returns nil on success, or the failure to surface.
    private nonisolated static func runTailscaleServe(port: Int) -> ServeSetupFailure? {
        let run = runTailscale(tailscaleServeArguments(httpsPort: port), timeout: serveTimeout)
        if run.launched, run.exitCode == 0 { return nil }
        return serveFailure(launched: run.foundCLI, exitCode: run.exitCode, stderr: run.stderr)
    }

    nonisolated static func tailscaleServeArguments(httpsPort: Int) -> [String] {
        ["serve", "--bg", "--https=\(httpsPort)", "http://127.0.0.1:\(companionPort)"]
    }

    // Pure so the mapping from Tailscale's wording to a remedy can be tested without a tailnet.
    nonisolated static func serveFailure(launched: Bool, exitCode: Int32, stderr: String) -> ServeSetupFailure {
        guard launched else {
            return ServeSetupFailure(
                message: "Toki couldn't run the tailscale command. Install Tailscale, or use the guide to set HTTPS up by hand.",
                remedy: nil,
                isUnrecognized: false
            )
        }
        let text = stderr.lowercased()
        if text.contains("timed out") {
            return ServeSetupFailure(
                message: "Enabling HTTPS timed out, which usually means Tailscale is still provisioning a certificate. Try again in a moment.",
                remedy: nil,
                isUnrecognized: false
            )
        }
        if text.contains("operator") || text.contains("access denied") || text.contains("must be run as root") {
            return ServeSetupFailure(
                message: "Tailscale only lets its operator change serve settings, and that isn't this account yet. Run this once in Terminal, then try again.",
                remedy: "sudo tailscale set --operator=$USER",
                isUnrecognized: false
            )
        }
        if text.contains("logged out") || text.contains("not logged in") || text.contains("needslogin") {
            return ServeSetupFailure(
                message: "Tailscale isn't signed in on this Mac, so it can't serve anything. Sign in, then try again.",
                remedy: "tailscale up",
                isUnrecognized: false
            )
        }
        if text.contains("unknown flag") || text.contains("unknown option") || text.contains("flag provided but not defined") {
            return ServeSetupFailure(
                message: "This Tailscale version does not support the selected HTTPS port syntax. Update Tailscale, then try again.",
                remedy: nil,
                isUnrecognized: false
            )
        }
        if text.contains("cert") || text.contains("https") {
            return ServeSetupFailure(
                message: "This tailnet doesn't have HTTPS certificates enabled, so there's no certificate to serve with. Turn on HTTPS Certificates in the Tailscale admin console, then try again.",
                remedy: nil,
                isUnrecognized: false
            )
        }
        let detail = stderr.isEmpty ? "exit code \(exitCode)" : stderr
        return ServeSetupFailure(message: detail, remedy: nil, isUnrecognized: true)
    }

    // A Cloudflare quick tunnel gives this Mac a public HTTPS address with no account or DNS setup;
    // the tunnel proxies to the same server, so the phone hits one origin (no mixed content, no CORS).
    static func cloudflaredExecutable() -> URL? {
        let candidates = ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared"]
        if let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    nonisolated static func parseTunnelHost(from text: String) -> String? {
        guard let range = text.range(
            of: #"https://[a-z0-9-]+\.trycloudflare\.com"#,
            options: .regularExpression
        ) else {
            return nil
        }
        return URL(string: String(text[range]))?.host
    }

    func startTunnel() {
        guard tunnelProcess == nil else { return }
        let executable = Self.cloudflaredExecutable()
        if tunnelProcessFactory == nil, executable == nil {
            tunnelError = "cloudflared isn't installed. Install it with `brew install cloudflared`, then reopen this menu."
            return
        }
        let executableURL = executable ?? URL(fileURLWithPath: "/cloudflared")
        tunnelError = nil
        tunnelHost = nil
        isStartingTunnel = true

        let arguments = ["tunnel", "--url", "http://127.0.0.1:\(port)"]
        let task: Process
        do {
            if let tunnelProcessFactory {
                task = try tunnelProcessFactory(executableURL, arguments)
            } else {
                let productionTask = Process()
                productionTask.executableURL = executableURL
                productionTask.arguments = arguments
                task = productionTask
            }
        } catch {
            isStartingTunnel = false
            tunnelError = "Couldn't launch cloudflared."
            return
        }
        let output = Pipe()
        task.standardOutput = output
        task.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self, weak task] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8),
                  let host = Self.parseTunnelHost(from: text),
                  let dispatcher = self?.callbackDispatcher else { return }
            dispatcher { [weak self, weak task] in
                guard let self, let task, self.tunnelProcess === task, self.tunnelHost == nil else { return }
                self.tunnelHost = host
                self.isStartingTunnel = false
            }
        }
        task.terminationHandler = { [weak self, weak task] proc in
            guard let dispatcher = self?.callbackDispatcher else { return }
            dispatcher { [weak self, weak task] in
                guard let self, let task, proc === task, self.tunnelProcess === task else { return }
                self.tunnelProcess = nil
                if self.tunnelHost == nil, self.hostMode == .tunnel, self.tunnelError == nil {
                    self.tunnelError = "The Cloudflare tunnel stopped before it was ready."
                }
                self.tunnelHost = nil
                self.isStartingTunnel = false
            }
        }
        tunnelProcess = task
        do {
            try task.run()
        } catch {
            task.terminationHandler = nil
            output.fileHandleForReading.readabilityHandler = nil
            tunnelProcess = nil
            isStartingTunnel = false
            tunnelError = "Couldn't launch cloudflared."
            return
        }
    }

    func stopTunnel() {
        isStartingTunnel = false
        tunnelHost = nil
        guard let task = tunnelProcess else { return }
        task.terminationHandler = nil
        (task.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        (task.standardError as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        tunnelProcess = nil
        if task.isRunning {
            task.terminate()
        }
    }

    // `tailscale serve status --json` reports a Web handler map keyed by "<host>:<port>", each with
    // a Proxy target. Ready means the selected HTTPS port's root handler forwards to our loopback port.
    /// What `tailscale serve status` says about our port; unreadable is a separate answer from not-served.
    enum ServeState: Equatable, Sendable {
        case ready
        case conflict
        case notServing
        case unreadable(String)
    }

    /// Hosts that mean "this Mac" in a serve target; matching one literal spelling read a working serve as absent.
    private nonisolated static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "0.0.0.0"]

    /// True when a serve target points at this Mac on `port`, whatever scheme, path, or loopback spelling.
    nonisolated static func proxyTargetsLocalPort(_ proxy: String, port: Int) -> Bool {
        var rest = proxy.trimmingCharacters(in: .whitespaces)
        if let scheme = rest.range(of: "://") {
            rest = String(rest[scheme.upperBound...])
        }
        if let slash = rest.firstIndex(of: "/") {
            rest = String(rest[..<slash])
        }
        guard let colon = rest.lastIndex(of: ":") else { return false }
        let host = String(rest[..<colon])
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        guard Int(rest[rest.index(after: colon)...]) == port else { return false }
        return loopbackHosts.contains(host)
    }

    /// The port a `Web` key ("<host>:<port>") serves on; an IPv6 host has its own colons, so split on the last.
    nonisolated static func servedPort(fromWebKey key: String) -> Int? {
        guard let colon = key.lastIndex(of: ":") else { return nil }
        return Int(key[key.index(after: colon)...])
    }

    /// The `.ts.net` host `tailscale serve` reports, used when `tailscale status` can't supply the name.
    nonisolated static func servedTailscaleHost(from data: Data?, port: Int = defaultTailscaleHTTPSPort) -> String? {
        guard let root = tailscaleJSONObject(from: data),
              let web = root["Web"] as? [String: Any] else { return nil }
        for key in web.keys.sorted() {
            guard let colon = key.lastIndex(of: ":") else { continue }
            guard servedPort(fromWebKey: key) == port else { continue }
            let host = String(key[..<colon])
            if isTailscaleDNSHost(host) { return host }
        }
        return nil
    }

    nonisolated static func serveState(from data: Data?, port: Int) -> ServeState {
        guard let data else {
            return .unreadable("Toki couldn't read `tailscale serve status`.")
        }
        guard let root = tailscaleJSONObject(from: data) else {
            return .unreadable("Tailscale's serve status wasn't readable.")
        }
        let web = root["Web"] as? [String: Any] ?? [:]

        var sawConflict = false
        var sawSelectedPort = false
        for (hostPort, value) in web {
            guard servedPort(fromWebKey: hostPort) == port else { continue }
            sawSelectedPort = true
            guard let entry = value as? [String: Any],
                  let handlers = entry["Handlers"] as? [String: Any] else {
                sawConflict = true
                continue
            }
            var rootIsOurProxy = false
            for (path, value) in handlers {
                guard let handler = value as? [String: Any] else {
                    sawConflict = true
                    continue
                }
                let proxy = handler["Proxy"] as? String
                if path == "/", let proxy, proxyTargetsLocalPort(proxy, port: companionPort) {
                    rootIsOurProxy = true
                    continue
                }
                sawConflict = true
            }
            if !rootIsOurProxy {
                sawConflict = true
            }
        }
        if let tcp = root["TCP"] as? [String: Any], let listener = tcp[String(port)] {
            let settings = listener as? [String: Any]
            let isHTTPS = settings?["HTTPS"] as? Bool == true && settings?["TCPForward"] == nil
            if !sawSelectedPort || !isHTTPS { sawConflict = true }
        }
        if sawConflict { return .conflict }
        return sawSelectedPort ? .ready : .notServing
    }

    private static func isTailscaleAddress(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    private static func interfaceIPv4Addresses() -> [(name: String, ip: String)] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }

        var result: [(name: String, ip: String)] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(interface.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuffer, socklen_t(hostBuffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            result.append((String(cString: interface.ifa_name), String(cString: hostBuffer)))
        }
        return result
    }

    static func qrImage(for string: String, scale: CGFloat = 10) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
