import Foundation

enum GrokUsageClient {
    static let minimumUnifiedVersion = "2.0.6"
    static let candidateNames = ["grok", "agent"]

    struct ParsedVersion: Equatable, Sendable {
        let version: String
        let isUnified: Bool
    }

    struct ResolvedCLI: Equatable, Sendable {
        let commandName: String
        let executableURL: URL
        let resolvedPath: String
        let version: String
    }

    enum Resolution: Equatable, Sendable {
        case unified(ResolvedCLI)
        case outdated(commandName: String, version: String, isUnified: Bool)
        case missing
    }

    struct AuthenticationStatus: Equatable, Sendable {
        let isAuthenticated: Bool
        let email: String?
    }

    struct AuthFileFingerprint: Equatable, Sendable {
        let modified: Date?
        let size: UInt64?
        let inode: UInt64?
    }

    private struct UsageReport: Decodable {
        struct PayAsYouGo: Decodable {
            let mode: String?
            let usedCents: Int?
            let limitCents: Int?
        }

        let status: String
        let plan: String?
        let period: String?
        let usedPercent: Double?
        let resetsAt: String?
        let payAsYouGo: PayAsYouGo?
        let partialFailure: String?
    }

    private struct WhoAmIReport: Decodable {
        struct UserInfo: Decodable {
            let email: String?
        }

        let isAuthenticated: Bool?
        let userInfo: UserInfo?
    }

    private struct CachedResolution {
        let resolution: Resolution
        let expiresAt: Date
        let executableMtime: Date?
    }

    private struct CachedAuthentication {
        let resolvedPath: String
        let authFingerprint: AuthFileFingerprint?
        let status: AuthenticationStatus
        let expiresAt: Date
    }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var resolutionCache: CachedResolution?
    private nonisolated(unsafe) static var authCache: CachedAuthentication?
    private static let resolutionCacheTTL: TimeInterval = 30
    private static let authCacheTTL: TimeInterval = 30

    static func parseVersion(_ raw: String) -> ParsedVersion? {
        guard let firstLine = raw
            .split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty }) else {
            return nil
        }
        let pattern = #"^grok\s+(\d+\.\d+\.\d+)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: firstLine, range: NSRange(firstLine.startIndex..., in: firstLine)),
              let versionRange = Range(match.range(at: 1), in: firstLine) else {
            return nil
        }
        let version = String(firstLine[versionRange])
        let isUnified = firstLine.lowercased().contains("[unified]")
        return ParsedVersion(version: version, isUnified: isUnified)
    }

    static func isSupportedUnified(_ parsed: ParsedVersion) -> Bool {
        parsed.isUnified
            && UpdateChecker.compareVersions(parsed.version, minimumUnifiedVersion) != .orderedAscending
    }

    static func parseWhoAmI(_ data: Data) -> AuthenticationStatus? {
        guard let report = try? JSONDecoder().decode(WhoAmIReport.self, from: data),
              let isAuthenticated = report.isAuthenticated else {
            return nil
        }
        guard isAuthenticated else {
            return AuthenticationStatus(isAuthenticated: false, email: nil)
        }
        let email = report.userInfo?.email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validEmail = email.flatMap { $0.contains("@") ? $0 : nil }
        return AuthenticationStatus(isAuthenticated: true, email: validEmail)
    }

    static func parseWhoAmIEmail(_ data: Data) -> String? {
        parseWhoAmI(data)?.email
    }

    /// Drops the resolved email if the auth file changed between `usage` and `whoami`,
    /// preventing one account's quota from being labelled with another account's email.
    static func verifiedIdentityEmail(
        _ email: String?,
        before: AuthFileFingerprint?,
        after: AuthFileFingerprint?
    ) -> String? {
        before == after ? email : nil
    }

    static func checkAuthentication(
        for cli: ResolvedCLI,
        cancellation: CLIJSONProcess.Cancellation? = nil,
        now: Date = Date()
    ) -> AuthenticationStatus? {
        guard let (workspace, environment) = try? CLIJSONProcess.makeWorkspace() else { return nil }
        defer { try? FileManager.default.removeItem(at: workspace) }
        return cachedAuthentication(
            for: cli,
            workspace: workspace,
            environment: environment,
            cancellation: cancellation ?? CLIJSONProcess.Cancellation(),
            now: now
        )
    }

    static func isUnauthenticatedError(_ stderr: String) -> Bool {
        let lowered = stderr.lowercased()
        return lowered.contains("not signed in") || lowered.contains("not logged in")
    }

    static func resolvedCLI(searchPath: String = agentCommandSearchPath) -> ResolvedCLI? {
        if case .unified(let cli) = cachedResolution(searchPath: searchPath) {
            return cli
        }
        return nil
    }

    /// Cached resolution for fast callers (onboarding scan, auto-detection, process classification).
    static func cachedResolution(searchPath: String = agentCommandSearchPath, now: Date = Date()) -> Resolution {
        if searchPath == agentCommandSearchPath {
            cacheLock.lock()
            let cached = resolutionCache
            cacheLock.unlock()
            if let cached, cached.expiresAt > now {
                if case .unified(let cli) = cached.resolution {
                    let currentTarget = cli.executableURL.resolvingSymlinksInPath().path
                    if currentTarget == cli.resolvedPath,
                       modificationDate(of: cli.resolvedPath) == cached.executableMtime {
                        return cached.resolution
                    }
                } else {
                    return cached.resolution
                }
            }
        }
        let fresh = resolveCLI(searchPath: searchPath)
        if searchPath == agentCommandSearchPath {
            storeCachedResolution(fresh, now: now)
        }
        return fresh
    }

    /// Paths that belong to the verified unified Grok Build binary (both the alias path and its
    /// symlink target, such as `~/.local/bin/agent` and `~/.grok/bin/agent-host`).
    static func verifiedExecutablePaths() -> Set<String> {
        guard case .unified(let cli) = cachedResolution() else { return [] }
        var paths: Set<String> = [cli.executableURL.path, cli.resolvedPath]
        for name in candidateNames {
            for candidate in UsageFetcher.installedCLIs(named: name) {
                let target = candidate.resolvingSymlinksInPath().path
                if target == cli.resolvedPath {
                    paths.insert(candidate.path)
                }
            }
        }
        return paths
    }

    static func resolveCLI(
        searchPath: String = agentCommandSearchPath,
        cancellation: CLIJSONProcess.Cancellation? = nil,
        probeVersion: ((URL) throws -> String?)? = nil
    ) -> Resolution {
        var seenTargets = Set<String>()
        var outdated: Resolution?

        for name in candidateNames {
            let candidates = UsageFetcher.installedCLIs(named: name, searchPath: searchPath)
            for candidate in candidates {
                let resolvedPath = candidate.resolvingSymlinksInPath().path
                guard seenTargets.insert(resolvedPath).inserted else { continue }
                let rawVersion: String?
                if let probeVersion {
                    rawVersion = try? probeVersion(candidate)
                } else {
                    rawVersion = defaultProbeVersion(executable: candidate, cancellation: cancellation)
                }
                guard let rawVersion, let parsed = parseVersion(rawVersion) else {
                    continue
                }
                if isSupportedUnified(parsed) {
                    return .unified(ResolvedCLI(
                        commandName: name,
                        executableURL: candidate,
                        resolvedPath: resolvedPath,
                        version: parsed.version
                    ))
                }
                if outdated == nil {
                    outdated = .outdated(commandName: name, version: parsed.version, isUnified: parsed.isUnified)
                }
            }
        }

        return outdated ?? .missing
    }

    static func snapshot(for account: AccountConfig, cancellation: CLIJSONProcess.Cancellation) throws -> AccountSnapshot {
        let resolution = resolveCLI(cancellation: cancellation)
        storeCachedResolution(resolution, now: Date())

        let cli: ResolvedCLI
        switch resolution {
        case .unified(let resolved):
            cli = resolved
        case .outdated:
            throw LocalizedErrorMessage("Update Grok Build to unified \(minimumUnifiedVersion) or later to read its usage.")
        case .missing:
            throw LocalizedErrorMessage("Install Grok Build (`grok` or `agent` \(minimumUnifiedVersion)+) and sign in to read its usage.")
        }

        let (workspace, environment) = try CLIJSONProcess.makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let authBefore = authFileFingerprint(environment: environment)
        let socketPath = workspace.appendingPathComponent("grok.sock").path
        let usageData: Data
        do {
            usageData = try runCLI(
                executable: cli.executableURL,
                arguments: ["usage", "--json", "--leader-socket", socketPath],
                workspace: workspace,
                environment: environment,
                label: "Grok Build usage",
                timeout: 20,
                captureStandardError: true,
                cancellation: cancellation
            )
        } catch let error as CLICommandError {
            if isUnauthenticatedError(error.standardError) {
                clearAuthCache()
                throw LocalizedErrorMessage("Sign in to Grok Build (`\(cli.commandName) login`) to read its usage.")
            }
            throw error
        }

        let authStatus = cachedAuthentication(
            for: cli,
            workspace: workspace,
            environment: environment,
            cancellation: cancellation
        )
        let authAfter = authFileFingerprint(environment: environment)
        if authBefore != authAfter {
            clearAuthCache()
        }
        let email = verifiedIdentityEmail(authStatus?.email, before: authBefore, after: authAfter)

        guard let snapshot = Self.snapshot(for: account, data: usageData, email: email) else {
            throw LocalizedErrorMessage("Grok Build did not report a weekly allowance. Check `\(cli.commandName) usage`.")
        }
        return snapshot
    }

    static func snapshot(
        for account: AccountConfig,
        data: Data,
        email: String? = nil,
        now: Date = Date()
    ) -> AccountSnapshot? {
        guard let report = try? JSONDecoder().decode(UsageReport.self, from: data) else {
            return nil
        }

        switch report.status {
        case "modelEndpoint":
            return AccountSnapshot(
                id: account.id,
                name: account.name,
                provider: .grok,
                primary: "API key mode",
                subtitle: "Using API key — no subscription allowance",
                remainingRatio: nil,
                metrics: [],
                accountInfo: emailAccountInfo(email),
                isError: false,
                isAgentDetectionOnly: true
            )
        case "ok":
            guard report.period?.lowercased() == "weekly",
                  let usedPercent = report.usedPercent,
                  usedPercent.isFinite, usedPercent >= 0 else {
                return nil
            }
            let reset: Date?
            if let rawReset = report.resetsAt {
                guard let parsedReset = resetDate(rawReset), parsedReset > now else { return nil }
                reset = parsedReset
            } else {
                reset = nil
            }
            let remainingPercent = max(0, min(100, 100 - usedPercent))
            let fraction = remainingPercent / 100
            let window = RateLimitWindow(
                label: "7d",
                percentLeft: Int(remainingPercent.rounded()),
                resetHint: reset.map { "resets in \(resetDescription(for: $0))" },
                resetAt: reset,
                duration: 7 * 86_400
            )
            let planName = report.plan?.trimmingCharacters(in: .whitespacesAndNewlines)
            let plan = planName.flatMap { $0.isEmpty ? nil : $0 }
            let planInfo = plan.map { [MetricLine(label: "Plan", value: $0)] } ?? []

            var metrics: [MetricLine] = []
            if let payg = report.payAsYouGo, let usedCents = payg.usedCents, usedCents > 0 {
                let spent = Double(usedCents) / 100
                if let limitCents = payg.limitCents, limitCents > 0 {
                    metrics.append(MetricLine(
                        label: "Pay-as-you-go",
                        value: "\(formatUSD(spent)) / \(formatUSD(Double(limitCents) / 100))"
                    ))
                } else {
                    metrics.append(MetricLine(label: "Pay-as-you-go", value: formatUSD(spent)))
                }
            }
            if let partial = report.partialFailure?.trimmingCharacters(in: .whitespacesAndNewlines),
               !partial.isEmpty {
                metrics.append(MetricLine(label: "Notice", value: partial))
            }

            return AccountSnapshot(
                id: account.id,
                name: account.name,
                provider: .grok,
                primary: "\(fraction.formatted(.percent.precision(.fractionLength(0...2)))) left",
                subtitle: plan ?? "Grok Build weekly allowance",
                remainingRatio: fraction,
                metrics: metrics,
                accountInfo: emailAccountInfo(email) + planInfo,
                primaryWindow: window
            )
        default:
            return nil
        }
    }

    private static func cachedAuthentication(
        for cli: ResolvedCLI,
        workspace: URL,
        environment: [String: String],
        cancellation: CLIJSONProcess.Cancellation,
        now: Date = Date()
    ) -> AuthenticationStatus? {
        let fingerprint = authFileFingerprint(environment: environment)
        cacheLock.lock()
        let cached = authCache
        cacheLock.unlock()
        if let cached,
           cached.resolvedPath == cli.resolvedPath,
           cached.authFingerprint == fingerprint,
           cached.expiresAt > now {
            return cached.status
        }

        let data = try? runCLI(
            executable: cli.executableURL,
            arguments: ["whoami", "--format", "json"],
            workspace: workspace,
            environment: environment,
            label: "Grok Build whoami",
            timeout: 5,
            captureStandardError: false,
            cancellation: cancellation
        )
        guard let status = data.flatMap(parseWhoAmI) else { return nil }
        let afterFingerprint = authFileFingerprint(environment: environment)
        if fingerprint == afterFingerprint {
            cacheLock.lock()
            authCache = CachedAuthentication(
                resolvedPath: cli.resolvedPath,
                authFingerprint: afterFingerprint,
                status: status,
                expiresAt: now.addingTimeInterval(authCacheTTL)
            )
            cacheLock.unlock()
        }
        return status
    }

    private static func defaultProbeVersion(
        executable: URL,
        cancellation: CLIJSONProcess.Cancellation?
    ) -> String? {
        guard let (workspace, environment) = try? CLIJSONProcess.makeWorkspace() else { return nil }
        defer { try? FileManager.default.removeItem(at: workspace) }
        let effectiveCancellation = cancellation ?? CLIJSONProcess.Cancellation()
        guard let data = try? runCLI(
            executable: executable,
            arguments: ["--version"],
            workspace: workspace,
            environment: environment,
            label: "Grok Build --version",
            timeout: 5,
            captureStandardError: false,
            cancellation: effectiveCancellation
        ) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func runCLI(
        executable: URL,
        arguments: [String],
        workspace: URL,
        environment: [String: String],
        label: String,
        timeout: TimeInterval,
        captureStandardError: Bool,
        cancellation: CLIJSONProcess.Cancellation
    ) throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = workspace
        process.environment = environment
        process.arguments = arguments
        let command = try CLIJSONProcess(
            process: process,
            label: label,
            cancellation: cancellation,
            captureStandardError: captureStandardError
        )
        defer { command.close() }
        return try command.readOutput(timeout: timeout)
    }

    private static func storeCachedResolution(_ resolution: Resolution, now: Date) {
        let mtime: Date?
        if case .unified(let cli) = resolution {
            mtime = modificationDate(of: cli.resolvedPath)
        } else {
            mtime = nil
        }
        cacheLock.lock()
        resolutionCache = CachedResolution(
            resolution: resolution,
            expiresAt: now.addingTimeInterval(resolutionCacheTTL),
            executableMtime: mtime
        )
        cacheLock.unlock()
    }

    private static func clearAuthCache() {
        cacheLock.lock()
        authCache = nil
        cacheLock.unlock()
    }

    private static func authFileFingerprint(environment: [String: String]) -> AuthFileFingerprint? {
        let home = environment["GROK_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "~/.grok"
        let path = expandedPath("\(home)/auth.json")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return nil
        }
        return AuthFileFingerprint(
            modified: attributes[.modificationDate] as? Date,
            size: (attributes[.size] as? NSNumber)?.uint64Value,
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        )
    }

    private static func modificationDate(of path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
    }
}
