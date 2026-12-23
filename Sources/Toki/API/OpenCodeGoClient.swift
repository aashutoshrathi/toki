import Foundation

// OpenCode Go is a subscription with the same shape as Codex: a rolling 5-hour window, a
// weekly one and a monthly one, each reporting how much of its allowance is used. The local
// OpenCode server already proxies those figures from the Console, so Toki asks the CLI for
// them (`opencode api --server <url> get /api/experimental/usage/limits`) instead of
// re-implementing Console sign-in against an endpoint OpenCode hasn't documented. Without
// `--server` the CLI starts a background server under Toki's identity. Everything here is optional: a
// BYO-key OpenCode install with no Go subscription keeps the local-spend card it always had.
struct OpenCodeGoLimits: Equatable {
    struct Window: Equatable {
        var label: String
        var percentUsed: Int
        var resetsAt: Date?
        var limited: Bool
    }

    static let rollingDuration: TimeInterval = 5 * 3600
    static let weeklyDuration: TimeInterval = 7 * 86_400
    static let monthlyDuration: TimeInterval = 30 * 86_400

    var workspaceName: String?
    var windows: [Window] = []

    var hasUsage: Bool { !windows.isEmpty }

    func droppingExpiredWindows(now: Date) -> OpenCodeGoLimits? {
        var current = self
        current.windows.removeAll { window in
            guard let resetsAt = window.resetsAt else { return false }
            return resetsAt <= now
        }
        return current.hasUsage ? current : nil
    }

    init(json: Any) {
        guard let root = json as? [String: Any] else { return }
        // `opencode api` wraps the response as {"location": ..., "data": ...}; accept the bare
        // payload too so a future CLI that prints the data directly still parses.
        let payload = (root["data"] as? [String: Any]) ?? root
        workspaceName = (payload["workspace"] as? [String: Any])?["name"] as? String
        guard let go = payload["go"] as? [String: Any] else { return }

        appendWindow("5h", go["rolling"])
        appendWindow("7d", go["weekly"])
        appendWindow("30d", go["monthly"])
    }

    private mutating func appendWindow(_ label: String, _ raw: Any?) {
        guard let window = raw as? [String: Any],
              let used = optionalNumber(window["percent"]) else { return }
        let limited = window["limited"] as? Bool ?? false
        let clamped = limited ? 100 : max(0, min(100, used))
        windows.append(Window(
            label: label,
            percentUsed: Int(clamped.rounded()),
            resetsAt: resetDate(window["resetsAt"]),
            limited: limited
        ))
    }

    var windowsAsRateLimits: [RateLimitWindow] {
        windows.map { window in
            RateLimitWindow(
                label: window.label,
                percentLeft: max(0, 100 - window.percentUsed),
                resetHint: window.resetsAt.map { "resets in \(resetDescription(for: $0))" },
                resetAt: window.resetsAt,
                duration: Self.duration(for: window.label)
            )
        }
    }

    private static func duration(for label: String) -> TimeInterval {
        switch label {
        case "5h": return rollingDuration
        case "7d": return weeklyDuration
        default: return monthlyDuration
        }
    }
}

struct OpenCodeBackgroundServer: Decodable, Equatable {
    let pid: Int32
    let url: String
    let password: String?

    static func registrationURL(environment: [String: String], home: URL) -> URL {
        let stateHome = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".local/state")
        return stateHome.appendingPathComponent("opencode/service.json")
    }

    static func running(registration: URL, isProcessAlive: (Int32) -> Bool) -> OpenCodeBackgroundServer? {
        guard let data = try? Data(contentsOf: registration),
              let server = try? JSONDecoder().decode(OpenCodeBackgroundServer.self, from: data),
              server.pid > 0,
              isProcessAlive(server.pid) else {
            return nil
        }
        return server
    }
}

struct OpenCodeGoLimitsCache {
    static let lifetime: TimeInterval = 60

    private var entry: (fetchedAt: Date, limits: OpenCodeGoLimits?)?

    mutating func limits(
        now: Date,
        runningServer: () -> OpenCodeBackgroundServer?,
        fetch: (OpenCodeBackgroundServer) -> OpenCodeGoLimits?
    ) -> OpenCodeGoLimits? {
        if let entry, now.timeIntervalSince(entry.fetchedAt) < Self.lifetime {
            return entry.limits
        }
        guard let server = runningServer() else {
            return entry?.limits?.droppingExpiredWindows(now: now)
        }
        let fetched = fetch(server)
        entry = (now, fetched)
        return fetched
    }
}

enum OpenCodeGoClient {
    // The official installer puts the CLI under ~/.opencode/bin, which is not on the search
    // path the agent detectors use, so name it here before falling back to the usual spots.
    static let searchPath = ["$HOME/.opencode/bin", agentCommandSearchPath].joined(separator: ":")

    static let limitsPath = "/api/experimental/usage/limits"

    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var cachedBinary: String?

    // The CLI call is a subprocess (~0.5s), so re-reading on every refresh would be wasteful
    // for a number that moves slowly. A minute matches what OpenCode's own usage plugin polls.
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache = OpenCodeGoLimitsCache()

    // Reads the Go allowance, or nil when there is nothing to read: OpenCode not installed,
    // no Go subscription, or an older CLI without the endpoint. While OpenCode's background
    // server is not running, the last allowance read since launch stands until its windows
    // reset. None of those are errors worth surfacing - the local usage card still stands.
    static func limits(now: Date = Date()) -> OpenCodeGoLimits? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cache.limits(
            now: now,
            runningServer: {
                OpenCodeBackgroundServer.running(
                    registration: OpenCodeBackgroundServer.registrationURL(
                        environment: ProcessInfo.processInfo.environment,
                        home: FileManager.default.homeDirectoryForCurrentUser
                    ),
                    isProcessAlive: { pid in kill(pid, 0) == 0 }
                )
            },
            fetch: { server in
                resolvedBinary().flatMap { fetch(from: server, binary: $0) }
            }
        )
    }

    static func fetch(from server: OpenCodeBackgroundServer, binary: String) -> OpenCodeGoLimits? {
        let output = Shell.output(
            binary,
            ["api", "--server", server.url, "get", limitsPath],
            cwd: NSHomeDirectory(),
            environment: server.password.map { ["OPENCODE_PASSWORD": $0] }
        )
        return parse(output: output)
    }

    static func resolvedBinary() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let cachedBinary { return cachedBinary }
        guard let resolved = try? OpenCodeBinaryResolver.resolve() else { return nil }
        cachedBinary = resolved
        return resolved
    }

    // Split from the subprocess so tests can parse a recorded response.
    static func parse(output: String?) -> OpenCodeGoLimits? {
        guard let output,
              let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        let limits = OpenCodeGoLimits(json: json)
        return limits.hasUsage ? limits : nil
    }
}

enum OpenCodeBinaryResolver {
    // A single absolute path to a regular executable, or nil. Kept pure so a test can drive the
    // ladder without a real install answering.
    static func resolve(pathProbe: () throws -> String?, isExecutable: (String) -> Bool) rethrows -> String? {
        guard let probed = try pathProbe()?.trimmingCharacters(in: .whitespacesAndNewlines),
              probed.hasPrefix("/"),
              !probed.contains("\n"),
              isExecutable(probed) else {
            return nil
        }
        return probed
    }

    static func resolve() throws -> String? {
        try resolve(pathProbe: shellPathProbe, isExecutable: CodexBinaryResolver.isRegularExecutable)
    }

    // `whence -p` only ever names an external executable; `2>/dev/null || true` keeps a missing
    // CLI from turning into a thrown shell error.
    private static func shellPathProbe() throws -> String? {
        let output = try SecretResolver.runShell("PATH=\"\(OpenCodeGoClient.searchPath):$PATH\" whence -p opencode 2>/dev/null || true")
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
