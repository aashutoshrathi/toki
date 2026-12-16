import AppKit
import ApplicationServices
import Darwin
import Foundation

struct AgentSessionUsage: Hashable, Sendable {
    let cost: Double?
    let currencyCode: String
    let tokensInput: Int
    let tokensOutput: Int

    init(cost: Double?, tokensInput: Int, tokensOutput: Int, currencyCode: String = "USD") {
        self.cost = cost
        self.currencyCode = Money(amount: 0, currencyCode: currencyCode).currencyCode
        self.tokensInput = tokensInput
        self.tokensOutput = tokensOutput
    }

    var displayCost: String? {
        cost.map { formatMoney(Money(amount: $0, currencyCode: currencyCode)) }
    }

    var displayTokens: String {
        "\(formatCompact(Double(tokensInput))) in / \(formatCompact(Double(tokensOutput))) out"
    }

    var displayLine: String? {
        guard tokensInput > 0 || tokensOutput > 0 else { return displayCost }
        if let costStr = displayCost {
            return "\(costStr) • \(displayTokens)"
        }
        return displayTokens
    }
}

// An agent stopped waiting on the user: a question, or a pending permission prompt.
struct AgentAttention: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case question
        case permission
    }

    let kind: Kind

    let prompt: String?

    var summary: String {
        if let prompt, !prompt.isEmpty { return prompt }
        return kind == .question ? "Waiting on your answer" : "Waiting for permission"
    }
}

// Where a row came from. Almost every agent is a process the `ps` scan found; Zed's built-in
// agent runs inside the Zed app and only exists as a row in Zed's own thread store, so it has no
// process to signal, no memory reading, and no terminal to open.
enum AgentOrigin: Hashable, Sendable {
    case process
    case threadStore
}

struct ActiveAgent: Identifiable, Hashable, Sendable {
    let id: Int32
    let provider: Provider
    let directory: String?
    let chatTitle: String?
    let hostApp: HostApp?
    /// Needed to focus the right copy when two builds share a bundle identifier.
    let hostProcessID: Int32?
    let lastActivity: Date?
    let processID: Int32
    let runtime: String
    let terminalTTY: String?
    // Resident set size in kB from `ps rss=`.
    let memoryKB: Int
    // Kept so termination can confirm the PID still refers to this process.
    let command: String
    // Per-session cost and token usage, resolved from local session data when available.
    let sessionUsage: AgentSessionUsage?
    // Set when the session is parked waiting on the user (a question or a permission prompt).
    let attention: AgentAttention?
    // The resolved session/transcript file, disambiguated by process start time. Passed to Remote
    // Control so it shows each co-located agent's own transcript instead of re-guessing by cwd.
    var sessionPath: String? = nil
    var branch: String? = nil
    var worktree: String? = nil
    var origin: AgentOrigin = .process
    var t3Thread: T3CodeThreadStore.Thread? = nil
    // For Codex, the resolved CODEX_HOME of the running process (default ~/.codex). This is
    // the signal that maps a session to the account that signed it in; other providers leave
    // it nil and stay provider-scoped.
    var codexHome: String? = nil
    // A short marker (the terminal tty) appended to the title only when another agent would
    // otherwise show the same one - several agents in one project can resolve to the same
    // session, and identical rows can't be told apart. Set by a post-scan pass.
    var disambiguator: String? = nil
    // Rex terminal block and server endpoint (read from REX_BLOCK / REX_SERVER) for exact pane
    // focus and Remote Control routing without Apple Events or Accessibility.
    var rexBlock: String? = nil
    var rexServer: String? = nil
    // Attached tmux target when the agent runs inside tmux, so click-to-focus can select the
    // exact tmux window/pane and then focus the terminal tab hosting the attached client.
    var tmuxRoute: AgentSessionResolver.TmuxRoute? = nil

    var needsInput: Bool { attention != nil }

    // A thread-store row names a conversation, not a process, so there is nothing to signal.
    var canTerminate: Bool { origin == .process }

    // Primary label: the conversation title, else the project folder, else the provider.
    var title: String {
        guard let disambiguator else { return baseTitle }
        return "\(baseTitle) · \(disambiguator)"
    }

    private var baseTitle: String {
        if let chatTitle { return chatTitle }
        if let folder = directory.map({ ($0 as NSString).lastPathComponent }), !folder.isEmpty, folder != "/" {
            return folder
        }
        return "\(provider.displayName) agent"
    }

    var memoryDisplay: String {
        let mb = Double(memoryKB) / 1024
        return mb >= 1024 ? String(format: "%.1f GB", mb / 1024) : String(format: "%.0f MB", mb)
    }

    // Relative to home when meaningful; root and app-bundle cwds carry no useful project.
    var directoryDisplay: String? {
        guard let directory, directory != "/", !directory.contains("/.app/"), !directory.hasSuffix(".app") else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if directory == home { return "~" }
        if directory.hasPrefix(home + "/") { return "~" + directory.dropFirst(home.count) }
        return directory
    }

    // A rich context string combining the path with the git branch and worktree, if available.
    var contextDisplay: String? {
        guard let path = directoryDisplay else { return nil }
        
        let displayWorktree = worktree.flatMap { wt -> String? in
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            if wt == home { return "~" }
            if wt.hasPrefix(home + "/") { return "~" + wt.dropFirst(home.count) }
            return wt
        }
        
        if let wt = displayWorktree, let br = branch {
            if wt != path {
                return "\(wt) (\(br)) \u{2022} \(path)"
            } else {
                return "\(wt) (\(br))"
            }
        } else if let br = branch {
            return "\(path) (\(br))"
        }
        return path
    }

    // Whether navigation lands on an exact terminal tab (vs. a best-effort host-app focus).
    var hasTerminalTarget: Bool { terminalTTY != nil || rexBlock != nil }
}

enum ActiveAgentScanner {
    private struct Candidate {
        let pid: Int32
        let parentPID: Int32
        let provider: Provider
        let command: String
        let runtime: String
        let tty: String?
        let memoryKB: Int
    }

    // Immutable-per-process fields cached by PID; `command` guards against PID reuse. A tmux
    // host is the exception - it can change under a stable PID - so `hostViaTmux` marks entries
    // that must be re-resolved each scan rather than reused.
    private struct CacheEntry {
        let command: String
        let directory: String?
        let hostApp: HostApp?
        let hostProcessID: Int32?
        let hostViaTmux: Bool
        let tmuxRoute: AgentSessionResolver.TmuxRoute?
        let rexBlock: String?
        let rexServer: String?
        let branch: String?
        let worktree: String?
        let codexHome: String?
    }
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: [Int32: CacheEntry] = [:]

    private static func cachedEntry(for pid: Int32) -> CacheEntry? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cache[pid]
    }

    private static func setCachedEntry(_ entry: CacheEntry, for pid: Int32) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cache[pid] = entry
    }

    private static func pruneCache(alive: Set<Int32>) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cache = cache.filter { alive.contains($0.key) }
    }

    static func scan() async -> [ActiveAgent] {
        await Task.detached(priority: .utility) {
            guard let output = Shell.output("/bin/ps", ["-axo", "pid=,ppid=,tty=,etime=,rss=,command="]) else {
                DiagnosticLogger.shared.record(.warning, component: "agents", code: "scan_failed")
                return []
            }
            let verifiedGrokPaths = GrokUsageClient.verifiedExecutablePaths()
            let normalizedGrokPaths = normalizedVerifiedGrokPaths(verifiedGrokPaths)
            let candidates = output.split(separator: "\n").compactMap {
                parse(line: $0, verifiedGrokPaths: verifiedGrokPaths, normalizedGrokPaths: normalizedGrokPaths)
            }
            let roots = candidates.filter { candidate in
                if candidate.parentPID == ProcessInfo.processInfo.processIdentifier,
                   candidate.provider == .grok || candidate.provider == .antigravity { return false }
                return !candidates.contains { possibleParent in
                    possibleParent.pid == candidate.parentPID && possibleParent.provider == candidate.provider
                }
            }
            // Transcripts are assigned across the whole scan, not per agent: telling co-located
            // Claude agents apart needs to know about the siblings sharing their project folder.
            let contexts = roots.map(resolveContext)
            let sessions = AgentSessionResolver.assignClaudeSessions(
                contexts.compactMap { context -> AgentSessionResolver.ClaudeAgentIdentity? in
                    guard isClaudeFamily(context.candidate.provider) else { return nil }
                    return AgentSessionResolver.ClaudeAgentIdentity(
                        id: context.candidate.pid,
                        command: context.candidate.command,
                        cwd: context.directory,
                        startTime: context.startTime
                    )
                }
            )
            let t3Threads = T3CodeThreadStore.threads(forSessionPaths: contexts.compactMap { context in
                context.hostApp == .t3Code ? sessions[context.candidate.pid]?.path : nil
            })
            let processAgents = contexts.map { context in
                let session = sessions[context.candidate.pid]
                return buildAgent(context, session: session, t3Thread: session.flatMap { t3Threads[$0.path] })
            }
            let agents = disambiguate(
                withT3Threads(processAgents, psOutput: output)
                    + zedThreadAgents(alongside: processAgents, psOutput: output)
            )
            // Drop cache entries for PIDs that are no longer running.
            let alive = Set(candidates.map(\.pid))
            pruneCache(alive: alive)

            return agents.sorted { lhs, rhs in
                // Deliberately not sorted by needsInput: a row that moves while the pointer is
                // over it cancels the click. Attention is shown by the dot and badges instead.
                let l = lhs.lastActivity ?? .distantPast
                let r = rhs.lastActivity ?? .distantPast
                if l != r { return l > r }
                if lhs.provider.displayName != rhs.provider.displayName {
                    return lhs.provider.displayName < rhs.provider.displayName
                }
                return lhs.processID < rhs.processID
            }
        }.value
    }

    // I/O-free except for proc_pidpath on ambiguous `agent`/`agent-host` basenames; enrichment
    // happens later and only for root agents.
    private static func parse(
        line: Substring,
        verifiedGrokPaths: Set<String>,
        normalizedGrokPaths: Set<String>? = nil,
        resolvePIDPath: (Int32) -> String? = executablePath(ofPID:)
    ) -> Candidate? {
        let parts = line.split(maxSplits: 5, whereSeparator: { $0.isWhitespace })
        guard parts.count == 6, let pid = Int32(parts[0]), let parentPID = Int32(parts[1]) else { return nil }
        let memoryKB = Int(parts[4]) ?? 0
        let command = String(parts[5])
        let commandParts = command.split(whereSeparator: { $0.isWhitespace })
        guard let executablePath = commandParts.first else { return nil }
        let executablePathString = String(executablePath)
        let executable = executablePathString.split(separator: "/").last.map { $0.lowercased() } ?? ""
        let entrypoint = commandParts.dropFirst().first.map { String($0).lowercased() }

        // Classify by executable first.
        guard let provider = providerForProcess(
            executable: executable,
            executablePath: executablePathString,
            pid: pid,
            entrypoint: entrypoint,
            command: command,
            verifiedGrokPaths: verifiedGrokPaths,
            normalizedGrokPaths: normalizedGrokPaths,
            resolvePIDPath: resolvePIDPath
        ) else {
            return nil
        }

        // Reject GUI-app helper processes; a genuine in-bundle agent says "app-server".
        if command.range(of: ".app/contents/", options: .caseInsensitive) != nil,
           command.range(of: "app-server", options: .caseInsensitive) == nil {
            return nil
        }

        let ttyValue = String(parts[2])
        let tty = ttyValue == "??" || ttyValue == "-" ? nil : ttyValue
        return Candidate(pid: pid, parentPID: parentPID, provider: provider, command: command, runtime: String(parts[3]), tty: tty, memoryKB: memoryKB)
    }

    static func executablePath(ofPID pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func providerForCommand(
        _ command: String,
        pid: Int32? = nil,
        verifiedGrokPaths: Set<String> = GrokUsageClient.verifiedExecutablePaths(),
        resolvePIDPath: (Int32) -> String? = executablePath(ofPID:)
    ) -> Provider? {
        let parts = command.split(whereSeparator: { $0.isWhitespace })
        guard let first = parts.first else { return nil }
        let executablePath = String(first)
        let executable = executablePath.split(separator: "/").last.map { $0.lowercased() } ?? ""
        return providerForProcess(
            executable: executable,
            executablePath: executablePath,
            pid: pid,
            entrypoint: parts.dropFirst().first.map { String($0).lowercased() },
            command: command,
            verifiedGrokPaths: verifiedGrokPaths,
            resolvePIDPath: resolvePIDPath
        )
    }

    static func isOpenCodeServer(_ subcommand: String?) -> Bool {
        subcommand == "serve" || subcommand == "web"
    }

    private static func isGrokNonSessionSubcommand(_ subcommand: String?) -> Bool {
        switch subcommand {
        case "usage", "whoami", "--version", "-v", "version", "leader":
            return true
        default:
            return false
        }
    }

    // Symlink resolution touches the filesystem, so it happens once per scan
    // rather than once per `agent`-named process the scan classifies.
    static func normalizedVerifiedGrokPaths(_ verifiedGrokPaths: Set<String>) -> Set<String> {
        Set(verifiedGrokPaths.flatMap { path -> [String] in
            [path, URL(fileURLWithPath: path).resolvingSymlinksInPath().path]
        })
    }

    private static func isVerifiedGrokExecutable(
        _ executablePath: String,
        pid: Int32?,
        verifiedGrokPaths: Set<String>,
        normalizedGrokPaths: Set<String>? = nil,
        resolvePIDPath: (Int32) -> String?
    ) -> Bool {
        guard !verifiedGrokPaths.isEmpty else { return false }
        let normalizedVerified = normalizedGrokPaths ?? normalizedVerifiedGrokPaths(verifiedGrokPaths)
        func matches(_ path: String) -> Bool {
            if normalizedVerified.contains(path) { return true }
            guard path.hasPrefix("/") else { return false }
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return normalizedVerified.contains(resolved)
        }
        if matches(executablePath) { return true }
        if let pid, let pidPath = resolvePIDPath(pid), matches(pidPath) { return true }
        return false
    }

    private static func providerForProcess(
        executable: String,
        executablePath: String,
        pid: Int32?,
        entrypoint: String?,
        command: String,
        verifiedGrokPaths: Set<String>,
        normalizedGrokPaths: Set<String>? = nil,
        resolvePIDPath: (Int32) -> String?
    ) -> Provider? {
        // Ahead of every other match: an agent server Zed downloaded is Zed's session, whatever
        // CLI is inside it, and Zed is the only place it can be answered. The whole command is
        // matched rather than the entrypoint argument because the install path runs through
        // "Application Support", whose space splits that argument in two.
        if isZedAgentServer(command: command) { return .zed }
        // Never treat Toki's own ephemeral CLI usage/version probes as active user sessions.
        if command.contains("/toki-usage-") { return nil }
        if executable == "pi" { return .pi }
        if (executable == "node" || executable == "bun"), let entrypoint,
           entrypoint.contains("/@earendil-works/pi-coding-agent/")
            || entrypoint.contains("/@mariozechner/pi-coding-agent/") {
            return .pi
        }
        if executable == "opencode" { return isOpenCodeServer(entrypoint) ? nil : .openCode }
        if executable == "copilot" || (executable == "node" && entrypoint?.contains("/@github/copilot/") == true) { return .copilot }
        if executable == "codex" || executable.hasPrefix("codex-") || (executable == "node" && entrypoint?.contains("/@openai/codex/") == true) { return .codex }
        if executable == "claude" { return .claudeCode }
        if executable == "agy" { return .antigravity }
        if executable == "fx" { return .fx }
        if executable == "grok" {
            return isGrokNonSessionSubcommand(entrypoint) ? nil : .grok
        }
        if (executable == "agent" || executable == "agent-host"),
           isVerifiedGrokExecutable(
               executablePath,
               pid: pid,
               verifiedGrokPaths: verifiedGrokPaths,
               normalizedGrokPaths: normalizedGrokPaths,
               resolvePIDPath: resolvePIDPath
           ) {
            return isGrokNonSessionSubcommand(entrypoint) ? nil : .grok
        }
        if executable == "sarvam-code" { return .sarvamCode }
        return nil
    }

    // Zed downloads every agent server it runs - registry, bundled and custom alike - under its
    // own application-support folder, so one path fragment covers all of them and keeps a CLI the
    // user launched themselves out of it.
    static func isZedAgentServer(command: String) -> Bool {
        // Case-insensitive search rather than lowercasing a copy: this runs
        // against every process command on the Mac on every scan.
        command.range(of: "/zed/external_agents/", options: .caseInsensitive) != nil
    }

    // The Zed app itself, so a thread-store row can be opened even though it owns no process.
    // Matched on the bundle's executable rather than a split argument list, since a channel like
    // "Zed Preview.app" puts a space in the path.
    static func isZedApplication(command: String) -> Bool {
        guard let range = command.range(of: ".app/contents/macos/zed", options: .caseInsensitive) else {
            return false
        }
        let remainder = command[range.upperBound...]
        return remainder.isEmpty || remainder.first == " "
    }

    static func zedApplicationPID(psOutput: String) -> Int32? {
        for line in psOutput.split(separator: "\n") {
            let parts = line.split(maxSplits: 5, whereSeparator: { $0.isWhitespace })
            guard parts.count == 6, let pid = Int32(parts[0]), isZedApplication(command: String(parts[5])) else {
                continue
            }
            return pid
        }
        return nil
    }

    // How recently a Zed thread must have been written to count as a live session. Zed's own
    // agent leaves no process behind, so there is no "still running" to read - the sidebar row
    // would otherwise sit in the Agents tab forever.
    static let zedThreadActivityWindow: TimeInterval = 30 * 60

    // Zed's built-in agent runs inside the app, so nothing in `ps` represents it. Its threads are
    // read straight from Zed's store instead, minus any project an ACP server is already covering
    // (that one has a real process and belongs to it).
    static func zedThreadAgents(
        alongside processAgents: [ActiveAgent],
        psOutput: String,
        threads: [ZedThreadStore.Thread]? = nil,
        zedPID: Int32? = nil,
        now: Date = Date()
    ) -> [ActiveAgent] {
        guard let hostPID = zedPID ?? zedApplicationPID(psOutput: psOutput) else { return [] }
        let covered = Set(
            processAgents
                .filter { $0.provider == .zed }
                .compactMap { $0.directory.map { ($0 as NSString).resolvingSymlinksInPath } }
        )
        var seen: Set<String> = []
        // Newest first, so a folder with several threads keeps the one being worked in.
        let ordered = (threads ?? ZedThreadStore.threads())
            .sorted { ($0.updated ?? .distantPast) > ($1.updated ?? .distantPast) }
        return ordered.compactMap { thread in
            guard thread.isNative,
                  let updated = thread.updated, updated > now.addingTimeInterval(-zedThreadActivityWindow),
                  let directory = thread.directory else { return nil }
            let key = (directory as NSString).resolvingSymlinksInPath
            guard !covered.contains(key), seen.insert(key).inserted else { return nil }
            let identifier = syntheticID(for: key)
            return ActiveAgent(
                id: identifier,
                provider: .zed,
                directory: directory,
                chatTitle: thread.title ?? thread.displayAgentName,
                hostApp: HostApp.zed,
                hostProcessID: hostPID,
                lastActivity: updated,
                processID: identifier,
                runtime: "",
                terminalTTY: nil,
                memoryKB: 0,
                command: "",
                sessionUsage: nil,
                attention: nil,
                sessionPath: nil,
                origin: .threadStore
            )
        }
    }

    static func withT3Threads(
        _ processAgents: [ActiveAgent],
        psOutput: String,
        threads: [T3CodeThreadStore.OpenThread]? = nil,
        t3PID: Int32? = nil
    ) -> [ActiveAgent] {
        guard let hostPID = t3PID ?? t3ApplicationPID(psOutput: psOutput) else {
            return processAgents
        }
        let openThreads = threads ?? T3CodeThreadStore.openThreads()
        var linked = processAgents
        var covered = Set(processAgents.compactMap(\.t3Thread?.id))
        // Only a Claude process names its session; any other is the newest open chat in its folder.
        for index in linked.indices where linked[index].hostApp == .t3Code && linked[index].t3Thread == nil {
            guard let directory = linked[index].directory.map(resolvedPath),
                  let match = openThreads.first(where: { open in
                      !covered.contains(open.thread.id)
                          && provider(forT3Driver: open.driver) == linked[index].provider
                          && open.directory.map(resolvedPath) == directory
                  }) else {
                continue
            }
            linked[index].t3Thread = match.thread
            covered.insert(match.thread.id)
        }
        return linked + openThreads.compactMap { open in
            guard !covered.contains(open.thread.id), let provider = provider(forT3Driver: open.driver) else {
                return nil
            }
            var session: AgentSessionResolver.ResolvedSession?
            if provider == .claudeCode, let nativeID = open.nativeID, let directory = open.directory {
                session = AgentSessionResolver.claudeSession(id: nativeID, cwd: directory)
            }
            let identifier = syntheticID(for: "t3:\(open.thread.id)")
            var agent = ActiveAgent(
                id: identifier,
                provider: provider,
                directory: open.directory,
                chatTitle: open.thread.title,
                hostApp: HostApp.t3Code,
                hostProcessID: hostPID,
                lastActivity: open.updated,
                processID: identifier,
                runtime: "",
                terminalTTY: nil,
                memoryKB: 0,
                command: "",
                sessionUsage: session.flatMap(AgentSessionResolver.claudeUsage(of:)),
                attention: nil,
                sessionPath: session?.path,
                origin: .threadStore
            )
            agent.t3Thread = open.thread
            return agent
        }
    }

    private static func resolvedPath(_ path: String) -> String {
        (path as NSString).resolvingSymlinksInPath
    }

    private static func provider(forT3Driver driver: String) -> Provider? {
        switch driver {
        case "claudeAgent":
            return .claudeCode
        case "codex":
            return .codex
        case "opencode":
            return .openCode
        default:
            return nil
        }
    }

    static func isT3Application(command: String) -> Bool {
        // Same precedence as HostApp.match: the earliest host whose matcher
        // appears wins, so a command mentioning an earlier host as well as
        // T3 is that host's process, not T3's. Case-insensitive search
        // avoids lowercasing a copy of every command, which was the point.
        HostApp.match(command: command) == HostApp.t3Code
    }

    // The main app process, not its server child or helpers, so activation finds the running app.
    static func t3ApplicationPID(psOutput: String) -> Int32? {
        for line in psOutput.split(separator: "\n") {
            let parts = line.split(maxSplits: 5, whereSeparator: { $0.isWhitespace })
            guard parts.count == 6, let pid = Int32(parts[0]), parts[1] == "1",
                  isT3Application(command: String(parts[5])) else {
                continue
            }
            return pid
        }
        return nil
    }

    // Negative and stable, so a processless row keeps its identity across scans and can never be
    // confused with a real PID by anything that signals or navigates by one.
    static func syntheticID(for key: String) -> Int32 {
        var hash: UInt32 = 2_166_136_261
        for byte in key.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        return -Int32(max(1, hash & 0x7FFF_FFFF))
    }

    // Appends the terminal tty to any title shared by two or more agents, so several sessions
    // in one project folder (which can resolve to the same title) render as distinct rows that
    // each still open their own terminal.
    static func disambiguate(_ agents: [ActiveAgent]) -> [ActiveAgent] {
        let collisions = Dictionary(grouping: agents, by: \.title).filter { $0.value.count > 1 }
        guard !collisions.isEmpty else { return agents }
        return agents.map { agent in
            guard collisions[agent.title] != nil, let tty = agent.terminalTTY else { return agent }
            var marked = agent
            marked.disambiguator = tty.hasPrefix("/dev/") ? String(tty.dropFirst(5)) : tty
            return marked
        }
    }

    // A process's launch time, from `ps etime` ([[dd-]hh:]mm:ss) counted back from now, so a
    // session file's creation time can be matched to the agent that opened it.
    static func startDate(fromETime etime: String) -> Date? {
        var rest = Substring(etime)
        var days = 0
        if let dash = rest.firstIndex(of: "-") {
            days = Int(rest[..<dash]) ?? 0
            rest = rest[rest.index(after: dash)...]
        }
        let parts = rest.split(separator: ":").map { Int($0) ?? 0 }
        let hms: Int
        switch parts.count {
        case 3: hms = parts[0] * 3600 + parts[1] * 60 + parts[2]
        case 2: hms = parts[0] * 60 + parts[1]
        case 1: hms = parts[0]
        default: return nil
        }
        return Date().addingTimeInterval(-TimeInterval(days * 86400 + hms))
    }

    // The per-process facts that don't change as the conversation does, resolved once so the
    // session assignment can see every agent's folder before any agent is built.
    private struct ProcessContext {
        let candidate: Candidate
        let directory: String?
        let hostApp: HostApp?
        let hostProcessID: Int32?
        let tmuxRoute: AgentSessionResolver.TmuxRoute?
        let rexBlock: String?
        let rexServer: String?
        let startTime: Date?
        let branch: String?
        let worktree: String?
        let codexHome: String?
    }

    private static func isClaudeFamily(_ provider: Provider) -> Bool {
        provider == .claudeCode || provider == .claude || provider == .anthropic
    }

    // cwd and host app are cached here; title, usage and activity are read per scan in
    // buildAgent, since those change as the conversation evolves.
    private static func resolveContext(_ c: Candidate) -> ProcessContext {
        let cached = cachedEntry(for: c.pid)
        let reusable = cached?.command == c.command ? cached : nil
        // `lsof` reports the real cwd. The command-based fallback decodes Claude's lossy
        // dash-encoded project folder, so it must not win over the authoritative answer.
        let cwd = reusable?.directory
            ?? AgentSessionResolver.workingDirectory(ofPID: c.pid)
            ?? AgentSessionResolver.workingDirectory(fromCommand: c.command)
        // Resolving walks the process tree with up to eight `ps` calls, so it's cached. Reuse a
        // cached host only when it's a settled one: a resolved, non-tmux host (a stable terminal
        // like iTerm or VS Code), or a ttyless agent that has no host to find (re-walking those
        // every scan is the cost the cache exists to avoid). Re-resolve everything else each
        // scan - a cached-nil host on a tty-bearing agent (a detached tmux pane awaiting a
        // client) and any tmux host (whose client can change under a stable PID).
        let cachedHost = reusable.flatMap { entry -> CacheEntry? in
            if entry.hostApp != nil, !entry.hostViaTmux { return entry }
            if entry.hostApp == nil, c.tty == nil { return entry }
            return nil
        }
        let resolvedHost = cachedHost == nil ? AgentSessionResolver.hostApp(ofPID: c.pid, terminalTTY: c.tty) : nil
        let hostApp = cachedHost?.hostApp ?? resolvedHost?.app
        let hostProcessID = cachedHost?.hostProcessID ?? resolvedHost?.processID
        let hostViaTmux = cachedHost?.hostViaTmux ?? (resolvedHost?.viaTmux ?? false)
        let tmuxRoute = cachedHost?.tmuxRoute ?? resolvedHost?.tmuxRoute
        let rexEnv: AgentSessionResolver.RexEnvironment? = {
            if let cachedHost {
                return cachedHost.rexBlock.map { AgentSessionResolver.RexEnvironment(blockID: $0, server: cachedHost.rexServer) }
            }
            guard hostApp == .rex else { return nil }
            // When running inside tmux in Rex, read REX_BLOCK from the attached tmux client
            // rather than the pane process (whose inherited env may name an older block).
            let targetPID = tmuxRoute?.clientPID ?? c.pid
            if let env = AgentSessionResolver.rexEnvironment(ofPID: targetPID) {
                return env
            }
            // Fallback when macOS hides a binary's env from `ps -E` (SIP/hardened runtime) or
            // REX_BLOCK was unset: ask the local Rex server which terminal block owns the PID.
            if let blockID = RexCLI.blockID(forPID: targetPID) {
                return AgentSessionResolver.RexEnvironment(blockID: blockID, server: nil)
            }
            return nil
        }()
        let rexBlock = rexEnv?.blockID
        let rexServer = rexEnv?.server
        
        let branch = reusable?.branch ?? (cwd.flatMap { Shell.output("/usr/bin/git", ["rev-parse", "--abbrev-ref", "HEAD"], cwd: $0)?.trimmingCharacters(in: .whitespacesAndNewlines) })
        let worktree = reusable?.worktree ?? (cwd.flatMap { Shell.output("/usr/bin/git", ["rev-parse", "--show-toplevel"], cwd: $0)?.trimmingCharacters(in: .whitespacesAndNewlines) })
        // CODEX_HOME is fixed for the life of a process, so it is cached alongside cwd. Reading
        // the environment is one extra `ps -E` call, so it only happens for Codex processes and
        // only once per PID.
        let codexHome = reusable?.codexHome ?? (c.provider == .codex ? Self.codexHome(ofPID: c.pid) : nil)

        setCachedEntry(CacheEntry(command: c.command, directory: cwd, hostApp: hostApp, hostProcessID: hostProcessID, hostViaTmux: hostViaTmux, tmuxRoute: tmuxRoute, rexBlock: rexBlock, rexServer: rexServer, branch: branch, worktree: worktree, codexHome: codexHome), for: c.pid)
        return ProcessContext(
            candidate: c,
            directory: cwd,
            hostApp: hostApp,
            hostProcessID: hostProcessID,
            tmuxRoute: tmuxRoute,
            rexBlock: rexBlock,
            rexServer: rexServer,
            // The launch time is what separates two agents sharing one project folder.
            startTime: startDate(fromETime: c.runtime),
            branch: branch,
            worktree: worktree,
            codexHome: codexHome
        )
    }

    // The environment a Codex process was launched with. CODEX_HOME maps a session to the
    // account that signed it in; when it is absent the process used the default home
    // (~/.codex). A nil return means the read itself failed - the caller then keeps the
    // session provider-scoped rather than guessing.
    private static func codexHome(ofPID pid: Int32) -> String? {
        guard let environment = processEnvironment(pid: pid) else { return nil }
        return codexHome(environment: environment)
    }

    // `ps -E` glues the environment onto argv with spaces, so a prompt containing
    // "PATH=/usr/bin" looks like a readable environment and a CODEX_HOME with a space is cut
    // in half. KERN_PROCARGS2 returns the exact NUL-separated argv and environment instead.
    private static func processEnvironment(pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return environment(fromProcArgs2: Array(buffer.prefix(size)))
    }

    // Layout: argc, the executable path, NUL padding, argc argv strings, then the environment,
    // every string NUL terminated. Separated from the sysctl call so the boundaries are testable.
    static func environment(fromProcArgs2 buffer: [UInt8]) -> [String]? {
        let headerSize = MemoryLayout<Int32>.size
        guard buffer.count >= headerSize else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc >= 0 else { return nil }
        var index = headerSize
        func nextString() -> String? {
            guard index < buffer.count else { return nil }
            var end = index
            while end < buffer.count, buffer[end] != 0 { end += 1 }
            // No terminator means the buffer was cut short: a partial read, not a value.
            guard end < buffer.count else { return nil }
            let value = String(decoding: buffer[index..<end], as: UTF8.self)
            index = end + 1
            return value
        }
        guard nextString() != nil else { return nil }
        while index < buffer.count, buffer[index] == 0 { index += 1 }
        for _ in 0..<Int(argc) {
            guard nextString() != nil else { return nil }
        }
        var environment: [String] = []
        while index < buffer.count {
            // A partial entry means the buffer was cut short; that is a failed read, not data.
            guard let entry = nextString() else { return nil }
            if !entry.isEmpty { environment.append(entry) }
        }
        // The kernel omits the environment entirely for some processes. An empty list is not
        // "this process had no environment"; it is "the read did not return one".
        guard !environment.isEmpty else { return nil }
        return environment
    }

    static func codexHome(environment: [String]) -> String? {
        for entry in environment where entry.hasPrefix("CODEX_HOME=") {
            let value = String(entry.dropFirst("CODEX_HOME=".count))
            return value.isEmpty ? nil : expandedPath(value)
        }
        // A readable environment with no CODEX_HOME means the process used the default home.
        return expandedPath("~/.codex")
    }

    // `session` is Claude's assigned transcript; every field it backs is read from that one file
    // rather than re-resolved four times, which also keeps them describing the same conversation.
    private static func buildAgent(_ context: ProcessContext, session: AgentSessionResolver.ResolvedSession?, t3Thread: T3CodeThreadStore.Thread?) -> ActiveAgent {
        let c = context.candidate
        let cwd = context.directory
        let isClaude = isClaudeFamily(c.provider)
        let isAntigravity = c.provider == .antigravity
        let antigravitySession = isAntigravity
            ? AgentSessionResolver.antigravitySession(cwd: cwd, pid: c.pid)
            : nil
        let now = Date()
        // One resolution for every field the row shows. Claude parses its
        // transcript once here (title, usage and attention all read the same
        // cached parse, where each used to re-stat the file), Antigravity
        // already resolved its session above, and every other provider goes
        // through sessionFields so its store is queried once per scan, not
        // once per field.
        let claudeParsed = isClaude
            ? session.flatMap { AgentSessionResolver.claudeSession(at: $0.path, modified: $0.modified) }
            : nil
        let fields = (!isClaude && !isAntigravity)
            ? AgentSessionResolver.sessionFields(
                provider: c.provider, command: c.command, cwd: cwd,
                startTime: context.startTime, pid: c.pid, now: now
            )
            : nil
        return ActiveAgent(
            id: c.pid,
            provider: c.provider,
            directory: cwd,
            chatTitle: isClaude
                ? t3Thread?.title ?? claudeParsed?.title
                : isAntigravity ? antigravitySession?.title : fields?.title,
            hostApp: context.hostApp,
            hostProcessID: context.hostProcessID,
            lastActivity: isClaude
                ? session?.modified
                : isAntigravity ? antigravitySession?.lastActive : fields?.lastActivity,
            processID: c.pid,
            runtime: c.runtime,
            terminalTTY: c.tty,
            memoryKB: c.memoryKB,
            command: c.command,
            sessionUsage: isClaude ? claudeParsed?.usage : fields?.usage,
            attention: isClaude
                ? claudeParsed.flatMap {
                    AgentSessionResolver.attention(from: $0, modified: session?.modified, now: now)
                }
                : fields?.attention,
            sessionPath: isClaude
                ? session?.path
                : isAntigravity ? antigravitySession?.transcriptPath : fields?.sessionPath,
            branch: context.branch,
            worktree: context.worktree,
            t3Thread: t3Thread,
            codexHome: context.codexHome,
            rexBlock: context.rexBlock,
            rexServer: context.rexServer,
            tmuxRoute: context.tmuxRoute
        )
    }
}

enum AgentTerminateOutcome: String, Sendable {
    case signalSent = "signal_sent"
    case staleTarget = "stale_target"
    case notAProcess = "not_a_process"
    case signalFailed = "signal_failed"
}

@MainActor
enum ActiveAgentTerminator {
    // SIGTERM, not SIGKILL, so the agent can exit cleanly. The PID is re-checked first:
    // macOS reuses PIDs and the confirmation dialog can sit open for a while.
    @discardableResult
    static func terminate(_ agent: ActiveAgent) -> AgentTerminateOutcome {
        // A thread-store row is a conversation inside a running editor, not a process of its own;
        // the only PID behind it is the editor's, and that must never be the one we signal.
        guard agent.canTerminate else {
            DiagnosticLogger.shared.record(.warning, component: "agents", code: "terminate_not_a_process")
            return .notAProcess
        }
        guard let output = Shell.output("/bin/ps", ["-p", String(agent.processID), "-o", "uid=,command="])?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !output.isEmpty else {
            DiagnosticLogger.shared.record(.warning, component: "agents", code: "terminate_stale_pid")
            return .staleTarget
        }
        let parts = output.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard parts.count == 2,
              let uid = uid_t(parts[0]),
              uid == geteuid(),
              String(parts[1]).trimmingCharacters(in: .whitespaces) == agent.command else {
            DiagnosticLogger.shared.record(.warning, component: "agents", code: "terminate_stale_pid")
            return .staleTarget
        }
        if kill(agent.processID, SIGTERM) == 0 {
            return .signalSent
        }
        return errno == ESRCH ? .staleTarget : .signalFailed
    }
}

@MainActor
enum ActiveAgentNavigator {
    // Off the main actor: osascript or CLI helpers can block on an unresponsive terminal,
    // and waiting on them synchronously froze the app.
    static func navigate(to agent: ActiveAgent) {
        if let url = agent.t3Thread?.url {
            NSWorkspace.shared.open(url)
            return
        }
        // For tmux panes, the host terminal owns the attached tmux client's TTY rather than the
        // pane's own PTY; select the tmux pane first, then focus the client's tab/block.
        let targetTTY = agent.tmuxRoute?.clientTTY ?? agent.terminalTTY
        var device: String?
        if let tty = targetTTY, isSafeTTY(tty) {
            device = tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
        }
        let resolvedDevice = device
        let resolvedHostBundleID = agent.hostApp?.bundleID
        let tmuxRoute = agent.tmuxRoute
        let rexBlock = agent.rexBlock
        let rexServer = agent.rexServer

        Task.detached(priority: .userInitiated) {
            if let tmuxRoute {
                selectTmuxPane(tmuxRoute)
            }
            if resolvedHostBundleID == HostApp.rex.bundleID {
                if let rexBlock {
                    _ = RexCLI.focus(blockID: rexBlock, server: rexServer)
                }
                await MainActor.run { activateHostApp(for: agent) }
                return
            }
            if let device = resolvedDevice,
               terminalScripts(tty: device, hostBundleID: resolvedHostBundleID).contains(where: runAppleScript) {
                return
            }
            await MainActor.run { activateHostApp(for: agent) }
        }
    }

    nonisolated private static func selectTmuxPane(_ route: AgentSessionResolver.TmuxRoute) {
        guard let tmux = AgentSessionResolver.tmuxBinary() else { return }
        _ = Shell.output(tmux, ["-S", route.socket, "select-window", "-t", route.windowID])
        _ = Shell.output(tmux, ["-S", route.socket, "select-pane", "-t", route.paneID])
    }

    nonisolated private static func terminalScripts(tty: String, hostBundleID: String?) -> [String] {
        switch hostBundleID {
        case HostApp.iTerm.bundleID:
            [iTermScript(tty: tty)]
        case HostApp.ghostty.bundleID:
            [ghosttyScript(tty: tty)]
        case HostApp.terminal.bundleID:
            [terminalScript(tty: tty)]
        default:
            [iTermScript(tty: tty), ghosttyScript(tty: tty), terminalScript(tty: tty)]
        }
    }

    private static func activateHostApp(for agent: ActiveAgent) {
        // By PID first: two builds of a terminal share a bundle identifier, so an
        // identifier lookup can raise the copy that does not hold this agent. Only when
        // that PID is a regular activatable app, though: VS Code's integrated terminal runs
        // under a "Code Helper" process whose activation policy is .prohibited, so activating
        // it silently does nothing - the click has to fall through to the real app below.
        if let hostProcessID = agent.hostProcessID,
           let running = NSRunningApplication(processIdentifier: pid_t(hostProcessID)),
           running.activationPolicy == .regular {
            running.activate(options: [.activateAllWindows])
            raiseWorkspaceWindow(pid: running.processIdentifier, bundleID: running.bundleIdentifier, directory: agent.directory)
            return
        }

        // Fall back to identity: for a helper-hosted app (VS Code) or daemon-hosted terminal
        // (Rex Server.app), this raises the real GUI app. The host's own bundle id is matched
        // first and exactly, so with both VS Code and VS Code Insiders running the click lands
        // on the variant that actually holds the agent rather than whichever the system happens
        // to list first.
        if let host = agent.hostApp, activate(bundleID: host.bundleID, directory: agent.directory) {
            return
        }
        // Only when the ancestry walk named no host: raise any known terminal that's running.
        for bundleID in [
            HostApp.iTerm.bundleID,
            HostApp.ghostty.bundleID,
            HostApp.rex.bundleID,
            HostApp.terminal.bundleID,
            "com.microsoft.VSCode"
        ]
        where activate(bundleID: bundleID, directory: agent.directory) {
            return
        }
        DiagnosticLogger.shared.record(.warning, component: "agents", code: "navigation_unavailable")
    }

    @discardableResult
    private static func activate(bundleID: String, directory: String?) -> Bool {
        guard let application = NSWorkspace.shared.runningApplications.first(where: {
            $0.activationPolicy == .regular && $0.bundleIdentifier == bundleID
        }) else { return false }
        application.activate(options: [.activateAllWindows])
        raiseWorkspaceWindow(pid: application.processIdentifier, bundleID: bundleID, directory: directory)
        return true
    }

    private static let workspaceWindowBundleIDs: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.visualstudio.code.oss",
        "com.vscodium",
    ]

    private static var didPromptAccessibility = false

    private static func hasAccessibilityAccess() -> Bool {
        if AXIsProcessTrusted() { return true }
        if !didPromptAccessibility {
            didPromptAccessibility = true
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        return false
    }

    private static func raiseWorkspaceWindow(pid: pid_t, bundleID: String?, directory: String?) {
        guard let bundleID, workspaceWindowBundleIDs.contains(bundleID), let directory,
              !WorkspaceWindowMatcher.nameCandidates(for: directory).isEmpty,
              hasAccessibilityAccess() else { return }

        let app = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windows = windowsValue as? [AXUIElement] else { return }

        let infos = windows.map {
            WorkspaceWindowMatcher.WindowInfo(title: windowTitle($0) ?? "", documentPath: windowDocumentPath($0))
        }
        guard let index = WorkspaceWindowMatcher.pick(directory: directory, windows: infos) else { return }
        let target = windows[index]
        AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(target, kAXRaiseAction as CFString)
    }

    private static func windowTitle(_ window: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func windowDocumentPath(_ window: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &value) == .success,
              let document = value as? String else { return nil }
        return WorkspaceWindowMatcher.documentPath(fromRawValue: document)
    }

    nonisolated private static func isSafeTTY(_ value: String) -> Bool {
        value.range(of: #"^(/dev/)?[a-zA-Z0-9]+$"#, options: .regularExpression) != nil
    }

    nonisolated private static func runAppleScript(_ source: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }

        // Ceiling: focusing a tab is near-instant, so anything still running is stuck.
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard !process.isRunning else {
            process.terminate()
            DiagnosticLogger.shared.record(.warning, component: "agents", code: "applescript_timeout")
            return false
        }
        return process.terminationStatus == 0
    }

    // By bundle id, not name: `tell application "iTerm2"` is ambiguous once iTermAI is also
    // installed, and can raise a blocking "Where is...?" chooser.
    nonisolated private static func iTermScript(tty: String) -> String {
        """
        if application id "\(HostApp.iTerm.bundleID)" is running then
          tell application id "\(HostApp.iTerm.bundleID)"
            repeat with w in windows
              repeat with t in tabs of w
                repeat with s in sessions of t
                  if tty of s is "\(tty)" then
                    select t
                    select s
                    activate
                    return
                  end if
                end repeat
              end repeat
            end repeat
          end tell
        end if
        error "TTY not found"
        """
    }

    nonisolated private static func ghosttyScript(tty: String) -> String {
        """
        if application id "\(HostApp.ghostty.bundleID)" is running then
          tell application id "\(HostApp.ghostty.bundleID)"
            repeat with t in terminals
              if tty of t is "\(tty)" then
                focus t
                return
              end if
            end repeat
          end tell
        end if
        error "TTY not found"
        """
    }

    nonisolated private static func terminalScript(tty: String) -> String {
        """
        if application id "\(HostApp.terminal.bundleID)" is running then
          tell application id "\(HostApp.terminal.bundleID)"
            repeat with w in windows
              repeat with t in tabs of w
                if tty of t is "\(tty)" then
                  set selected of t to true
                  set index of w to 1
                  activate
                  return
                end if
              end repeat
            end repeat
          end tell
        end if
        error "TTY not found"
        """
    }
}

/// Thin wrapper around Rex's local CLI (`rex`) for focusing terminal blocks without macOS
/// Automation or Accessibility permissions.
enum RexCLI {
    static func candidatePaths(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String] {
        [
            "\(home)/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
            "/opt/homebrew/bin/rex",
            "/usr/local/bin/rex",
            "\(home)/.local/bin/rex",
            "/usr/bin/rex",
        ]
    }

    static func binaryPath(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String? {
        candidatePaths(home: home).first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func baseArguments(server: String?) -> [String] {
        var args = ["--autostart=false"]
        if let server, AgentSessionResolver.isSafeRexServer(server) {
            args.append(contentsOf: ["-S", server])
        }
        return args
    }

    static func focus(blockID: String, server: String?) -> Bool {
        guard AgentSessionResolver.isSafeRexBlock(blockID),
              let binary = binaryPath() else { return false }
        let base = baseArguments(server: server)
        guard run(binary, base + ["focus", "-s", blockID, blockID]) != nil else { return false }
        selectSessionIfMultiple(binary: binary, base: base, blockID: blockID)
        return true
    }

    static func blockID(forPID pid: Int32, server: String? = nil) -> String? {
        guard pid > 0, let binary = binaryPath() else { return nil }
        let base = baseArguments(server: server)
        guard let lsData = run(binary, base + ["ls", "--json"]),
              let lsJSON = try? JSONSerialization.jsonObject(with: lsData) as? [String: Any],
              let sessions = lsJSON["sessions"] as? [[String: Any]]
        else { return nil }

        let wanted = Int(pid)
        for session in sessions {
            guard let sessionID = session["session_id"] as? String,
                  let blocksData = run(binary, base + ["block", "ls", "-s", sessionID, "--json"]),
                  let blocksJSON = try? JSONSerialization.jsonObject(with: blocksData) as? [String: Any],
                  let blocks = blocksJSON["blocks"] as? [[String: Any]]
            else { continue }

            for block in blocks where block["creator_name"] as? String == "com.superlogical.terminal" {
                guard let blockID = block["block_id"] as? String,
                      AgentSessionResolver.isSafeRexBlock(blockID),
                      let procData = run(binary, base + ["block", "call", "-s", sessionID, "-b", blockID, "process"]),
                      let procJSON = try? JSONSerialization.jsonObject(with: procData) as? [String: Any]
                else { continue }
                if processInfoMatchesPID(procJSON, wanted: wanted) {
                    return blockID
                }
            }
        }
        return nil
    }

    static func processInfoMatchesPID(_ info: [String: Any], wanted: Int) -> Bool {
        if let child = info["child"] as? [String: Any], child["pid"] as? Int == wanted {
            return true
        }
        if let fg = info["foreground"] as? [String: Any], fg["pid"] as? Int == wanted {
            return true
        }
        if let ancestors = info["ancestors"] as? [[String: Any]],
           ancestors.contains(where: { $0["pid"] as? Int == wanted }) {
            return true
        }
        return false
    }

    // Best-effort multi-session switching in Rex.app when Rex's own Remote Control setting is on.
    // Fails silently when off or when only one session exists, keeping Rex navigation zero-permission.
    private static func selectSessionIfMultiple(binary: String, base: [String], blockID: String) {
        guard let lsData = run(binary, base + ["ls", "--json"]),
              let lsJSON = try? JSONSerialization.jsonObject(with: lsData) as? [String: Any],
              let sessions = lsJSON["sessions"] as? [[String: Any]],
              sessions.count > 1,
              let inspectData = run(binary, base + ["block", "inspect", blockID, "--json"]),
              let inspectJSON = try? JSONSerialization.jsonObject(with: inspectData) as? [String: Any],
              let sessionID = inspectJSON["session_id"] as? String,
              let clientsData = run(binary, base + ["client", "ls", "--json"]),
              let clientsJSON = try? JSONSerialization.jsonObject(with: clientsData) as? [String: Any],
              let clients = clientsJSON["clients"] as? [[String: Any]],
              let appClientID = clients.first(where: { ($0["info"] as? [String: Any])?["kind"] as? String == "app" })?["client_id"] as? String
        else { return }

        var args = base + ["-C", appClientID, "do", "session.select", "session_id=\(sessionID)"]
        if let block = inspectJSON["block"] as? [String: Any],
           let windowID = block["window_id"] as? String, !windowID.isEmpty {
            args.append("window_id=\(windowID)")
        }
        _ = run(binary, args)
    }

    // Drains stdout concurrently while the child runs so output exceeding the ~64 KB pipe buffer
    // never blocks the child before the timeout expires.
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 5) -> Data? {
        final class OutputBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Data()
            func set(_ data: Data) { lock.withLock { value = data } }
            func get() -> Data { lock.withLock { value } }
        }

        let process = Process()
        let output = Pipe()
        let exited = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        // Release the write end we own, or a sibling process spawned later inherits it and
        // keeps the pipe open past this child's exit, stalling the read below forever.
        try? output.fileHandleForWriting.close()

        let box = OutputBox()
        let readHandle = output.fileHandleForReading
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.set(readHandle.readDataToEndOfFile())
            readDone.signal()
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 0.5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 0.5)
            }
            _ = readDone.wait(timeout: .now() + 0.5)
            return nil
        }

        _ = readDone.wait(timeout: .now() + 1)
        guard process.terminationStatus == 0 else { return nil }
        return box.get()
    }
}

enum WorkspaceWindowMatcher {
    struct WindowInfo: Equatable {
        let title: String
        let documentPath: String?
    }

    static func pick(directory: String, windows: [WindowInfo]) -> Int? {
        let candidates = nameCandidates(for: directory)
        guard !candidates.isEmpty else { return nil }

        for candidate in candidates {
            guard let rootPath = root(of: directory, named: candidate).map(resolved) else { continue }
            if let index = windows.firstIndex(where: { window in
                titleMatches(window.title, name: candidate)
                    && (window.documentPath.map { isPath(resolved($0), under: rootPath) } ?? false)
            }) {
                return index
            }
        }
        for candidate in candidates {
            guard let rootPath = root(of: directory, named: candidate).map(resolved) else { continue }
            let matches = windows.indices.filter { index in
                let window = windows[index]
                guard titleMatches(window.title, name: candidate) else { return false }
                if let document = window.documentPath,
                   let otherRoot = root(of: document, named: candidate).map(resolved),
                   otherRoot != rootPath {
                    return false
                }
                return true
            }
            if matches.count == 1 { return matches[0] }
        }
        return nil
    }

    static func resolved(_ path: String) -> String {
        (path as NSString).resolvingSymlinksInPath
    }

    static func documentPath(fromRawValue raw: String) -> String? {
        if let url = URL(string: raw), url.isFileURL { return url.path }
        if raw.hasPrefix("/") { return raw }
        return nil
    }

    static func titleMatches(_ title: String, name: String) -> Bool {
        title == name || title.hasSuffix(" \(name)")
    }

    static func isPath(_ path: String, under root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    static func nameCandidates(for directory: String) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var names: [String] = []
        var path = (directory as NSString).standardizingPath
        while !path.isEmpty, path != "/", path != home {
            let name = (path as NSString).lastPathComponent
            if !name.isEmpty, name != "/" { names.append(name) }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path { break }
            path = parent
        }
        return names
    }

    static func root(of directory: String, named candidate: String) -> String? {
        var path = (directory as NSString).standardizingPath
        while !path.isEmpty, path != "/" {
            if (path as NSString).lastPathComponent == candidate { return path }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path { break }
            path = parent
        }
        return nil
    }
}
