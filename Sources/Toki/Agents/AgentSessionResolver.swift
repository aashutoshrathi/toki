import Foundation

// Per-provider resolution of title, usage, attention and last activity from local session
// stores.
enum AgentSessionResolver {
    // The human/AI-assigned conversation title, if the provider records one.
    static func chatTitle(provider: Provider, command: String, cwd: String?, startTime: Date? = nil, pid: Int32? = nil) -> String? {
        switch provider {
        case .claudeCode, .claude, .anthropic:
            return claudeChatTitle(command: command, cwd: cwd, startTime: startTime)
        case .openCode:
            return openCodeChatTitle(cwd: cwd)
        case .grok:
            return newestGrokSession(cwd: cwd)?.title
        case .pi:
            return PiUsageClient.latestSession(cwd: cwd)?.title
        case .fx:
            return newestFxSession(cwd: cwd)?.title
        case .antigravity:
            return newestAntigravitySession(cwd: cwd, pid: pid)?.title
        case .zed:
            return zedThread(cwd: cwd).map { $0.title ?? $0.displayAgentName }
        default:
            return nil
        }
    }

    // Per-session cost and token usage, resolved from local session data when available.
    static func sessionUsage(provider: Provider, command: String, cwd: String?, startTime: Date? = nil) -> AgentSessionUsage? {
        switch provider {
        case .openCode:
            return openCodeSessionUsage(cwd: cwd)
        case .pi:
            return piSessionUsage(cwd: cwd)
        case .claudeCode, .claude, .anthropic:
            return claudeSessionUsage(command: command, cwd: cwd, startTime: startTime)
        default:
            return nil
        }
    }

    // Whether the session is parked waiting on the user, and what it's waiting for.
    static func attention(provider: Provider, command: String, cwd: String?, startTime: Date? = nil) -> AgentAttention? {
        switch provider {
        case .claudeCode, .claude, .anthropic:
            guard let session = newestClaudeSession(command: command, cwd: cwd, nearStart: startTime),
                  let parsed = claudeSession(at: session.path, modified: session.modified) else { return nil }
            return attention(from: parsed, modified: session.modified, now: Date())
        case .openCode:
            return openCodeAttention(cwd: cwd, now: Date())
        case .sarvamCode:
            return sarvamAttention(cwd: cwd, now: Date())
        default:
            return nil
        }
    }

    // The transcript file backing this agent, resolved with the process start time so co-located
    // agents map to their own session. Claude is the common co-located case; other providers let
    // Remote Control keep resolving by cwd.
    static func sessionPath(provider: Provider, command: String, cwd: String?, startTime: Date? = nil, pid: Int32? = nil) -> String? {
        switch provider {
        case .claudeCode, .claude, .anthropic:
            return newestClaudeSession(command: command, cwd: cwd, nearStart: startTime)?.path
        case .antigravity:
            return newestAntigravitySession(cwd: cwd, pid: pid)?.transcriptPath
        default:
            return nil
        }
    }

    /// Everything one agent row shows from its session store, resolved in one
    /// pass. The scanner used to ask for title, activity, usage, attention and
    /// path separately, and for several providers each question repeated the
    /// same underlying lookup: OpenCode spawned four sqlite3 processes per
    /// agent per scan, Grok re-read every session summary in the folder twice,
    /// Zed queried its thread store twice, fx re-parsed its index twice. At a
    /// 15-second scan cadence that is the app's steady-state cost, so the
    /// fields are resolved together here and the per-field functions above
    /// remain only for one-off callers.
    struct SessionFields: Sendable {
        var title: String?
        var lastActivity: Date?
        var usage: AgentSessionUsage?
        var attention: AgentAttention?
        var sessionPath: String?
    }

    static func sessionFields(
        provider: Provider,
        command: String,
        cwd: String?,
        startTime: Date? = nil,
        pid: Int32? = nil,
        now: Date = Date()
    ) -> SessionFields {
        switch provider {
        case .openCode:
            return openCodeFields(cwd: cwd, now: now)
        case .grok:
            let session = newestGrokSession(cwd: cwd)
            return SessionFields(title: session?.title, lastActivity: session?.lastActiveAt)
        case .pi:
            guard let session = PiUsageClient.latestSession(cwd: cwd) else { return SessionFields() }
            return SessionFields(
                title: session.title,
                lastActivity: session.modified,
                usage: PiUsageClient.sessionUsage(path: session.path)
            )
        case .fx:
            let session = newestFxSession(cwd: cwd)
            return SessionFields(title: session?.title, lastActivity: session?.lastActive)
        case .zed:
            let thread = zedThread(cwd: cwd)
            return SessionFields(
                title: thread.map { $0.title ?? $0.displayAgentName },
                lastActivity: thread?.updated
            )
        case .sarvamCode:
            return SessionFields(attention: sarvamAttention(cwd: cwd, now: now))
        default:
            return SessionFields(
                title: chatTitle(provider: provider, command: command, cwd: cwd, startTime: startTime, pid: pid),
                lastActivity: lastActivity(provider: provider, command: command, cwd: cwd, startTime: startTime, pid: pid),
                usage: sessionUsage(provider: provider, command: command, cwd: cwd, startTime: startTime),
                attention: attention(provider: provider, command: command, cwd: cwd, startTime: startTime),
                sessionPath: sessionPath(provider: provider, command: command, cwd: cwd, startTime: startTime, pid: pid)
            )
        }
    }

    // One sqlite3 process for everything the OpenCode row needs, where the
    // per-field lookups spawned four. Title comes from the newest titled
    // session and activity is the newest write, as before. Usage and the
    // running part each come from a single joined row (the newest session,
    // its newest running part), not one subquery per column: separate
    // ORDER BY ... LIMIT 1 subqueries could pick different rows when
    // time_updated ties, mixing one session's cost with another's tokens.
    // The rowid tie-breaker makes the newest-session pick identical in the
    // usage join and the running-part lookup.
    // Title and tool are sanitised of the unit separator and newline so a
    // stray control character cannot shift the fields and discard the row,
    // attention included.
    private static func openCodeFields(cwd: String?, now: Date) -> SessionFields {
        guard let cwd, let safe = safeSQLPath(cwd) else { return SessionFields() }
        let query = """
        SELECT \
        COALESCE(replace(replace(titled.title, char(31), ' '), char(10), ' '), ''), \
        COALESCE((SELECT MAX(time_updated) FROM session WHERE directory='\(safe)'), ''), \
        COALESCE(latest.cost, ''), \
        COALESCE(latest.tokens_input, ''), \
        COALESCE(latest.tokens_output, ''), \
        COALESCE(replace(replace(json_extract(running.data,'$.tool'), char(31), ' '), char(10), ' '), ''), \
        COALESCE(running.time_updated, '') \
        FROM (SELECT 1) AS anchor \
        LEFT JOIN (SELECT title FROM session WHERE directory='\(safe)' AND title != '' \
        ORDER BY time_updated DESC, rowid DESC LIMIT 1) AS titled ON 1 = 1 \
        LEFT JOIN (SELECT id, cost, tokens_input, tokens_output FROM session \
        WHERE directory='\(safe)' ORDER BY time_updated DESC, rowid DESC LIMIT 1) AS latest ON 1 = 1 \
        LEFT JOIN (SELECT data, time_updated FROM part \
        WHERE session_id = (SELECT id FROM session WHERE directory='\(safe)' \
        ORDER BY time_updated DESC, rowid DESC LIMIT 1) \
        AND json_extract(data,'$.state.status') = 'running' \
        ORDER BY time_updated DESC, rowid DESC LIMIT 1) AS running ON 1 = 1;
        """
        guard let raw = OpenCodeUsageClient.queryRow(query) else { return SessionFields() }
        return openCodeFields(fromRow: raw, now: now)
    }

    /// Parses the combined OpenCode row: title, activity ms, cost, tokens in,
    /// tokens out, running tool, running-part ms, unit-separated so a title
    /// containing a pipe or comma cannot shift the fields.
    static func openCodeFields(fromRow raw: String, now: Date) -> SessionFields {
        var parts = raw.split(separator: "\u{1f}", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
        // The query sanitises separators out of title and tool, but parse
        // defensively anyway: extra separators can only have come from the
        // title, so fold them back into it and keep the trailing six fields
        // (activity through running-part time) aligned from the right.
        if parts.count > 7 {
            let title = parts[..<(parts.count - 6)].joined(separator: " ")
            parts = [title] + Array(parts.suffix(6))
        }
        guard parts.count == 7 else { return SessionFields() }
        var fields = SessionFields()
        fields.title = parts[0].isEmpty ? nil : parts[0]
        if let ms = Double(parts[1]), ms > 0 {
            fields.lastActivity = Date(timeIntervalSince1970: ms / 1000)
        }
        if let tokensInput = Int(parts[3]), let tokensOutput = Int(parts[4]) {
            fields.usage = AgentSessionUsage(
                cost: optionalNumber(parts[2]),
                tokensInput: tokensInput,
                tokensOutput: tokensOutput
            )
        }
        // Same quiet-period reasoning as the standalone attention lookup: a
        // tool that is genuinely executing updates its row promptly, so only
        // a stale running row means "stopped, waiting on you".
        if let ms = Double(parts[6]) {
            let updated = Date(timeIntervalSince1970: ms / 1000)
            if now.timeIntervalSince(updated) >= attentionQuietPeriod {
                fields.attention = AgentAttention(
                    kind: .permission,
                    prompt: parts[5].isEmpty ? nil : "Allow \(parts[5])?"
                )
            }
        }
        return fields
    }

    /// A transcript file resolved for one agent, carrying the mtime the resolution already read so
    /// title, usage, attention and last-activity don't each re-stat it.
    struct ResolvedSession: Sendable, Equatable {
        let path: String
        let modified: Date?
    }

    /// What assigning sessions to co-located Claude agents needs to know about one running process.
    struct ClaudeAgentIdentity: Sendable {
        let id: Int32
        let command: String
        let cwd: String?
        let startTime: Date?

        init(id: Int32, command: String, cwd: String?, startTime: Date?) {
            self.id = id
            self.command = command
            self.cwd = cwd
            self.startTime = startTime
        }
    }

    // Everything a running Claude agent shows - its title, transcript, usage and attention - comes
    // from one transcript file, and picking it has to survive the conversation moving to a new file
    // mid-run: `/clear`, switching chats, and a rolled-over transcript all write a fresh .jsonl
    // hours after the process launched. Resolving per agent in isolation cannot do that and keep
    // co-located agents apart, so the whole project folder is assigned at once: agents are ordered
    // by launch, each owns the files created from its own launch until the next agent's, and within
    // that range the most recently written file - the live conversation - wins.
    static func assignClaudeSessions(
        _ agents: [ClaudeAgentIdentity],
        projectsRoot: String? = nil
    ) -> [Int32: ResolvedSession] {
        var result: [Int32: ResolvedSession] = [:]
        var claimed: Set<String> = []
        var byDirectory: [String: [ClaudeAgentIdentity]] = [:]

        for agent in agents {
            // An explicit --resume names the file outright, so it needs neither a project
            // directory nor the ordering below, and it claims that file against its neighbours.
            if let explicit = explicitClaudeSessionPath(command: agent.command, cwd: agent.cwd, projectsRoot: projectsRoot) {
                result[agent.id] = ResolvedSession(path: explicit, modified: modifiedDate(explicit))
                claimed.insert(explicit)
                continue
            }
            guard let cwd = agent.cwd else { continue }
            byDirectory[projectDir(cwd, root: projectsRoot), default: []].append(agent)
        }

        for (directory, group) in byDirectory {
            assignClaudeSessions(for: group, in: directory, claimed: &claimed, into: &result)
        }
        return result
    }

    private static func assignClaudeSessions(
        for agents: [ClaudeAgentIdentity],
        in directory: String,
        claimed: inout Set<String>,
        into result: inout [Int32: ResolvedSession]
    ) {
        let sessions = claudeSessionFiles(inProjectDir: directory)
        guard !sessions.isEmpty else { return }

        // Oldest process first: each agent's range ends where the next agent's begins, so an
        // earlier agent can never claim the file a later one opened at its own launch.
        //
        // The known limit of this: only the newest agent's range runs to the present, so if an
        // *earlier* co-located agent starts a new conversation, that file falls inside the newer
        // agent's range. Nothing in a transcript records which process wrote it - Claude Code
        // does not even hold the file open - so there is no signal that would settle it.
        let ordered = agents.sorted { ($0.startTime ?? .distantPast) < ($1.startTime ?? .distantPast) }
        for (index, agent) in ordered.enumerated() {
            let start = agent.startTime ?? .distantPast
            let lowerBound = start.addingTimeInterval(-sessionStartMatchWindow)
            // The next *distinct* launch, not simply the next agent: `ps etime` is whole seconds,
            // so two agents started in the same second read as simultaneous. Bounding the earlier
            // one at its own start would empty its range and leave it with no session at all;
            // sharing the range and letting `claimed` separate them is the honest answer.
            let upperBound = ordered.dropFirst(index + 1).compactMap(\.startTime).first { $0 > start }
            let owned = sessions.filter { session in
                guard !claimed.contains(session.path), let created = session.created, created >= lowerBound else {
                    return false
                }
                return upperBound.map { created < $0 } ?? true
            }
            // Nothing created since this process launched means it resumed a session whose file
            // predates it, so fall back to the newest transcript that predates this agent and no
            // other agent has claimed - never to a file a later agent just created.
            let fallback = sessions.filter { session in
                !claimed.contains(session.path) && (session.created.map { $0 < lowerBound } ?? true)
            }
            guard let pick = newestByModification(owned) ?? newestByModification(fallback) else { continue }
            claimed.insert(pick.path)
            result[agent.id] = ResolvedSession(path: pick.path, modified: pick.modified)
        }
    }

    private struct ClaudeSessionFile {
        let path: String
        let created: Date?
        let modified: Date?
    }

    private static func newestByModification(_ sessions: [ClaudeSessionFile]) -> ClaudeSessionFile? {
        sessions.max { ($0.modified ?? .distantPast) < ($1.modified ?? .distantPast) }
    }

    private static func claudeSessionFiles(inProjectDir directory: String) -> [ClaudeSessionFile] {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        return files.filter { $0.hasSuffix(".jsonl") }.map { name in
            let path = "\(directory)/\(name)"
            return ClaudeSessionFile(path: path, created: creationDate(path), modified: modifiedDate(path))
        }
    }

    static func claudeSession(id: String, cwd: String) -> ResolvedSession? {
        let path = "\(projectDir(cwd))/\(id).jsonl"
        guard FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return ResolvedSession(path: path, modified: modifiedDate(path))
    }

    // A session named on the command line: a full transcript path, or an id that resolves to one
    // inside the project folder.
    private static func explicitClaudeSessionPath(command: String, cwd: String?, projectsRoot: String? = nil) -> String? {
        if let resume = firstMatch(in: command, pattern: #"--resume\s+([^\s]+\.jsonl)"#) {
            return resume
        }
        if let sessionID = firstMatch(in: command, pattern: #"(?:--resume|--session-id|-r)[\s=]+([a-f0-9]{8}-[a-f0-9-]+)"#),
           let cwd, case let path = "\(projectDir(cwd, root: projectsRoot))/\(sessionID).jsonl",
           FileManager.default.fileExists(atPath: path) {
            return path
        }
        return nil
    }

    /// The conversation title recorded in an already-resolved transcript.
    static func claudeTitle(of session: ResolvedSession) -> String? {
        claudeSession(at: session.path, modified: session.modified)?.title
    }

    /// Cost and tokens from an already-resolved transcript.
    static func claudeUsage(of session: ResolvedSession) -> AgentSessionUsage? {
        claudeSession(at: session.path, modified: session.modified)?.usage
    }

    /// Whether an already-resolved transcript is parked waiting on the user.
    static func claudeAttention(of session: ResolvedSession, now: Date = Date()) -> AgentAttention? {
        guard let parsed = claudeSession(at: session.path, modified: session.modified) else { return nil }
        return attention(from: parsed, modified: session.modified, now: now)
    }

    struct ParsedClaudeSession: Sendable {
        var usage: AgentSessionUsage?
        /// Whether this counts as "blocked" depends on elapsed time, so that is left to the
        /// caller - baking it in here would expire the cache every second.
        var pendingTool: (name: String, question: String?)?
        /// The session's current permission mode ("auto", "acceptEdits", "plan", "default"),
        /// last value wins. In auto mode tools run without a prompt, so a pending tool_use is
        /// executing rather than waiting - the caller uses this to avoid a false permission
        /// attention.
        var permissionMode: String?
        var title: String?
    }

    // Session files reach hundreds of megabytes and grow while the agent works. The cache keeps
    // the running parse and the byte offset it reached, so a grown file only reads its new lines.
    private struct ClaudeCacheEntry {
        let modified: Date?
        let size: Int
        let fileNumber: Int?
        let offset: UInt64
        let accumulator: ClaudeSessionAccumulator
    }
    private nonisolated(unsafe) static var claudeCache: [String: ClaudeCacheEntry] = [:]
    private static let claudeCacheLock = NSLock()
    private static let claudeCacheLimit = 64

    static func claudeSession(at path: String, modified: Date?) -> ParsedClaudeSession? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attributes?[.size] as? Int) ?? 0
        let fileNumber = attributes?[.systemFileNumber] as? Int
        claudeCacheLock.lock()
        let cached = claudeCache[path]
        claudeCacheLock.unlock()
        if let cached, cached.modified == modified, cached.size == size, cached.fileNumber == fileNumber {
            return cached.accumulator.parsed
        }
        var accumulator = ClaudeSessionAccumulator()
        var offset: UInt64 = 0
        // Claude only appends, so anything other than the same file grown longer is parsed afresh.
        if let cached, cached.fileNumber == fileNumber, size > cached.size {
            accumulator = cached.accumulator
            offset = cached.offset
        }
        guard let end = JSONLines.forEachLine(inFileAt: path, from: offset, { accumulator.consume($0) }) else {
            return nil
        }
        let parsed = accumulator.parsed
        claudeCacheLock.lock()
        claudeCache[path] = ClaudeCacheEntry(
            modified: modified, size: size, fileNumber: fileNumber, offset: end, accumulator: accumulator
        )
        if claudeCache.count > claudeCacheLimit {
            let newest = claudeCache
                .filter { FileManager.default.fileExists(atPath: $0.key) }
                .sorted { ($0.value.modified ?? .distantPast) > ($1.value.modified ?? .distantPast) }
                .prefix(claudeCacheLimit)
            claudeCache = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        claudeCacheLock.unlock()
        return parsed
    }

    // A `part` row left in state.status "running" is OpenCode's equivalent of an unresolved
    // tool_use. The `permission` table is a persisted allow-list, not a queue of prompts.
    private static func openCodeAttention(cwd: String?, now: Date) -> AgentAttention? {
        guard let cwd, let safe = safeSQLPath(cwd) else { return nil }
        let query = """
        SELECT json_extract(data,'$.tool'), time_updated FROM part \
        WHERE session_id = (SELECT id FROM session WHERE directory='\(safe)' ORDER BY time_updated DESC LIMIT 1) \
        AND json_extract(data,'$.state.status') = 'running' \
        ORDER BY time_updated DESC LIMIT 1;
        """
        guard let raw = OpenCodeUsageClient.queryValue(query), !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let milliseconds = Double(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }

        // Same quiet-period reasoning as Claude: a tool that is genuinely executing updates
        // its row promptly, so only a stale `running` row means "stopped, waiting on you".
        let updated = Date(timeIntervalSince1970: milliseconds / 1000)
        guard now.timeIntervalSince(updated) >= attentionQuietPeriod else { return nil }

        let tool = parts[0].trimmingCharacters(in: .whitespaces)
        return AgentAttention(kind: .permission, prompt: tool.isEmpty ? nil : "Allow \(tool)?")
    }

    // Sarvam Code pauses a turn with `request_user_input`, whose call carries the same question
    // shape Claude's AskUserQuestion does. An unresolved call is one waiting on an answer.
    // The parsed attention for a Sarvam transcript, keyed by path and
    // validated by size and mtime. A waiting agent's file does not change,
    // so without this every scan re-read and re-parsed the whole transcript
    // to rediscover the same unanswered question.
    private struct SarvamAttentionEntry {
        let modified: Date?
        let size: Int
        let attention: AgentAttention?
    }
    private nonisolated(unsafe) static var sarvamAttentionCache: [String: SarvamAttentionEntry] = [:]
    private static let sarvamAttentionCacheLock = NSLock()
    private static let sarvamAttentionCacheLimit = 64

    private static func sarvamAttention(cwd: String?, now: Date) -> AgentAttention? {
        guard let session = newestSarvamSession(cwd: cwd) else { return nil }
        guard let modified = session.modified, now.timeIntervalSince(modified) >= attentionQuietPeriod else {
            return nil
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: session.path)
        let size = (attributes?[.size] as? Int) ?? -1
        sarvamAttentionCacheLock.lock()
        let cached = sarvamAttentionCache[session.path]
        sarvamAttentionCacheLock.unlock()
        if let cached, cached.modified == modified, cached.size == size {
            return cached.attention
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: session.path)) else { return nil }
        let attention = sarvamAttention(fromJSONLData: data)
        sarvamAttentionCacheLock.lock()
        sarvamAttentionCache[session.path] = SarvamAttentionEntry(
            modified: modified, size: size, attention: attention
        )
        if sarvamAttentionCache.count > sarvamAttentionCacheLimit {
            for key in BoundedCachePolicy.keysToEvict(
                entries: sarvamAttentionCache.map { (key: $0.key, modified: $0.value.modified) },
                limit: sarvamAttentionCacheLimit,
                keeping: session.path
            ) {
                sarvamAttentionCache.removeValue(forKey: key)
            }
        }
        sarvamAttentionCacheLock.unlock()
        return attention
    }

    static func sarvamAttention(fromJSONLData data: Data) -> AgentAttention? {
        var pending: [String: String?] = [:]
        var order: [String] = []

        for line in data.split(separator: 0x0A) {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let payload = record["payload"] as? [String: Any],
                  let type = payload["type"] as? String
            else { continue }

            switch type {
            case "function_call", "custom_tool_call", "local_shell_call":
                guard let id = (payload["call_id"] ?? payload["id"]) as? String else { continue }
                pending[id] = payload["name"] as? String == "request_user_input"
                    ? sarvamQuestion(arguments: payload["arguments"] as? String)
                    : .some(nil)
                order.append(id)
            case "function_call_output", "custom_tool_call_output":
                if let id = payload["call_id"] as? String {
                    pending.removeValue(forKey: id)
                    order.removeAll { $0 == id }
                }
            default:
                continue
            }
        }

        // Only a question is reported: an unresolved shell or edit call is Codex-style approval,
        // which the CLI may be running rather than prompting for.
        guard let last = order.last, let question = pending[last], let prompt = question else { return nil }
        return AgentAttention(kind: .question, prompt: prompt)
    }

    private static func sarvamQuestion(arguments: String?) -> String? {
        guard let arguments, let data = arguments.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let questions = parsed["questions"] as? [[String: Any]],
              let first = questions.first,
              let text = first["question"] as? String,
              !text.isEmpty
        else { return nil }
        return text
    }

    private static func newestSarvamSession(cwd: String?) -> ResolvedSession? {
        let root = SarvamCodeUsageClient.sessionRoot()
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: root),
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]
        ) else { return nil }

        var candidates: [ResolvedSession] = []
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "jsonl" {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            candidates.append(ResolvedSession(path: url.path, modified: values?.contentModificationDate))
        }
        candidates.sort { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }

        guard let cwd else { return candidates.first }
        let recent = candidates.prefix(80)
        return recent.first { sarvamSessionCwd(of: $0.path) == cwd } ?? candidates.first
    }

    private static func sarvamSessionCwd(of path: String) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? handle.close() }
        // The cwd is recorded in session_meta and turn_context, both near the head of the file.
        guard let head = try? handle.read(upToCount: 64 * 1024) else { return nil }
        for line in head.split(separator: 0x0A).prefix(20) {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = record["type"] as? String,
                  type == "session_meta" || type == "turn_context",
                  let payload = record["payload"] as? [String: Any],
                  let cwd = payload["cwd"] as? String, !cwd.isEmpty
            else { continue }
            return cwd
        }
        return nil
    }

    // A running tool writes its result within moments; a prompt sits indefinitely. Quiet time
    // is what separates them.
    private static let attentionQuietPeriod: TimeInterval = 10

    // A tool_use with no matching tool_result means the session stopped and is waiting.
    // `now` and `modified` are injected so the quiet-period gate is testable.
    static func claudeAttention(fromJSONLData data: Data, modified: Date?, now: Date) -> AgentAttention? {
        attention(from: parseClaudeSession(data: data), modified: modified, now: now)
    }

    static func attention(from parsed: ParsedClaudeSession, modified: Date?, now: Date) -> AgentAttention? {
        // A file still being written to is an agent that's working, not one that's waiting.
        guard let modified, now.timeIntervalSince(modified) >= attentionQuietPeriod else { return nil }
        guard let pending = parsed.pendingTool else { return nil }

        switch pending.name {
        case "AskUserQuestion":
            return AgentAttention(kind: .question, prompt: pending.question)
        case "ExitPlanMode", "EnterPlanMode":
            return AgentAttention(kind: .question, prompt: "Waiting on plan approval")
        default:
            // Auto mode runs every tool without a prompt, and acceptEdits does the same for
            // file edits, so a lingering tool_use there is a command still executing - not one
            // waiting on you. Only a mode that would actually prompt yields a permission alert.
            if parsed.permissionMode == "auto" || parsed.permissionMode == "bypassPermissions" { return nil }
            if parsed.permissionMode == "acceptEdits", isAutoAcceptedEdit(pending.name) { return nil }
            return AgentAttention(kind: .permission, prompt: "Allow \(pending.name)?")
        }
    }

    private static func isAutoAcceptedEdit(_ tool: String) -> Bool {
        ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(tool)
    }

    static func parseClaudeSession(data: Data) -> ParsedClaudeSession {
        var accumulator = ClaudeSessionAccumulator()
        for line in data.split(separator: 0x0A) {
            accumulator.consume(Data(line))
        }
        return accumulator.parsed
    }

    struct ClaudeSessionAccumulator {
        var totalInput = 0
        var totalOutput = 0
        var totalCost: Double?
        var pending: [String: (name: String, question: String?, sequence: Int)] = [:]
        var toolUseCount = 0
        // One turn spans several content-block lines that repeat the same cumulative usage;
        // counting each inflated totals ~78%.
        var seenMessages: Set<String> = []
        var permissionMode: String?
        // An explicit /rename (customTitle) wins over the inferred aiTitle; both are rewritten as
        // the conversation evolves, so the last of each is current.
        var customTitle: String?
        var aiTitle: String?

        mutating func consume(_ line: Data) {
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
            if let title = json["customTitle"] as? String, !title.isEmpty { customTitle = title }
            if let title = json["aiTitle"] as? String, !title.isEmpty { aiTitle = title }
            // Mode-change events and user lines both carry this, and neither has a `message`,
            // so read it before the guard below skips them.
            if let mode = json["permissionMode"] as? String { permissionMode = mode }
            guard let message = json["message"] as? [String: Any] else { return }

            if json["type"] as? String == "assistant",
               let usage = message["usage"] as? [String: Any],
               DailyActivityScanner.messageIdentity(json: json, message: message)
                   .map({ seenMessages.insert($0).inserted }) ?? true {
                let input = (usage["input_tokens"] as? Int) ?? 0
                let output = (usage["output_tokens"] as? Int) ?? 0
                let cacheWrite = (usage["cache_creation_input_tokens"] as? Int) ?? 0
                let cacheRead = (usage["cache_read_input_tokens"] as? Int) ?? 0
                // Cache reads and writes are input the model processed, and dominate a Claude
                // Code turn - the raw `input_tokens` alone reads as a few hundred tokens against
                // a real six-figure context. Counting them keeps "in" honest and consistent
                // with the cost below, which already prices all four token classes.
                totalInput += input + cacheWrite + cacheRead
                totalOutput += output
                if let model = message["model"] as? String,
                   let cost = ModelPricing.costUSD(
                       model: model,
                       inputTokens: input,
                       outputTokens: output,
                       cacheWriteTokens: cacheWrite,
                       cacheReadTokens: cacheRead
                   ) {
                    totalCost = (totalCost ?? 0) + cost
                }
            }

            // `api-request-blob` records re-echo tool_use blocks that were already answered.
            let recordType = json["type"] as? String
            guard recordType == "assistant" || recordType == "user",
                  let blocks = message["content"] as? [[String: Any]] else { return }
            for block in blocks {
                switch block["type"] as? String {
                case "tool_use":
                    guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                    let input = (block["input"] as? [String: Any]) ?? [:]
                    let question = (input["questions"] as? [[String: Any]])?.first?["question"] as? String
                    toolUseCount += 1
                    pending[id] = (name, question, toolUseCount)
                case "tool_result":
                    // Resolved - drop it from the pending set.
                    if let id = block["tool_use_id"] as? String { pending.removeValue(forKey: id) }
                default:
                    continue
                }
            }
        }

        var parsed: ParsedClaudeSession {
            var session = ParsedClaudeSession()
            session.permissionMode = permissionMode
            session.title = customTitle ?? aiTitle
            if totalInput > 0 || totalOutput > 0 {
                session.usage = AgentSessionUsage(cost: totalCost, tokensInput: totalInput, tokensOutput: totalOutput)
            }

            if let latest = pending.values.max(by: { $0.sequence < $1.sequence }) {
                session.pendingTool = (latest.name, latest.question)
            }
            return session
        }
    }

    // When the agent's session was last written - used to sort most-recent first.
    static func lastActivity(provider: Provider, command: String, cwd: String?, startTime: Date? = nil, pid: Int32? = nil) -> Date? {
        switch provider {
        case .claudeCode, .claude, .anthropic:
            return newestClaudeSession(command: command, cwd: cwd, nearStart: startTime)?.modified
        case .openCode:
            return openCodeLastActivity(cwd: cwd)
        case .grok:
            return newestGrokSession(cwd: cwd)?.lastActiveAt
        case .pi:
            return PiUsageClient.latestSession(cwd: cwd)?.modified
        case .fx:
            return newestFxSession(cwd: cwd)?.lastActive
        case .antigravity:
            return newestAntigravitySession(cwd: cwd, pid: pid)?.lastActive
        case .zed:
            return zedThread(cwd: cwd)?.updated
        default:
            return nil
        }
    }

    // The thread Zed recorded for this project folder. Zed hands an ACP server the worktree as
    // its working directory and tells it nothing else, so the folder is the only link back to the
    // conversation the user is actually looking at.
    private static func zedThread(cwd: String?) -> ZedThreadStore.Thread? {
        guard let cwd else { return nil }
        return ZedThreadStore.thread(forDirectory: cwd, in: ZedThreadStore.threads())
    }

    // Parsed Grok session summaries, keyed by path and validated by size and
    // mtime. Finding the newest session in a folder means looking at every
    // summary in it; the summaries of finished sessions never change, so
    // re-reading and re-parsing all of them on every scan was steady waste
    // that grew with the folder.
    private struct GrokSummaryEntry {
        let modified: Date?
        let size: Int
        let title: String?
        let lastActiveAt: Date?
    }
    private nonisolated(unsafe) static var grokSummaryCache: [String: GrokSummaryEntry] = [:]
    private static let grokSummaryCacheLock = NSLock()
    private static let grokSummaryCacheLimit = 256

    private static func grokSummary(at path: String) -> GrokSummaryEntry? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        guard attributes != nil else { return nil }
        let modified = attributes?[.modificationDate] as? Date
        let size = (attributes?[.size] as? Int) ?? -1
        grokSummaryCacheLock.lock()
        let cached = grokSummaryCache[path]
        grokSummaryCacheLock.unlock()
        if let cached, cached.modified == modified, cached.size == size {
            return cached
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let entry = GrokSummaryEntry(
            modified: modified,
            size: size,
            title: json["generated_title"] as? String,
            lastActiveAt: (json["last_active_at"] as? String).flatMap(parseGrokTimestamp)
        )
        grokSummaryCacheLock.lock()
        grokSummaryCache[path] = entry
        if grokSummaryCache.count > grokSummaryCacheLimit {
            for key in BoundedCachePolicy.keysToEvict(
                entries: grokSummaryCache.map { (key: $0.key, modified: $0.value.modified) },
                limit: grokSummaryCacheLimit,
                keeping: path
            ) {
                grokSummaryCache.removeValue(forKey: key)
            }
        }
        grokSummaryCacheLock.unlock()
        return entry
    }

    // ~/.grok/sessions/<encoded-cwd>/<uuid>/summary.json; last_active_at picks the newest.
    private static func newestGrokSession(cwd: String?) -> (title: String?, lastActiveAt: Date?)? {
        guard let cwd else { return nil }
        let encoded = cwd.replacingOccurrences(of: "/", with: "%2F")
        let dir = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.grok/sessions/\(encoded)"
        guard let sessionIDs = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        let sessions: [(title: String?, lastActiveAt: Date?)] = sessionIDs.compactMap { id in
            grokSummary(at: "\(dir)/\(id)/summary.json").map { ($0.title, $0.lastActiveAt) }
        }
        return sessions.max { ($0.lastActiveAt ?? .distantPast) < ($1.lastActiveAt ?? .distantPast) }
    }

    // The CLI writes microsecond precision, which ISO8601DateFormatter's 3-digit
    // fractional-seconds mode rejects. Whole seconds is all sorting needs.
    private static func parseGrokTimestamp(_ raw: String) -> Date? {
        guard let dotIndex = raw.firstIndex(of: ".") else {
            return ISO8601DateFormatter().date(from: raw)
        }
        return ISO8601DateFormatter().date(from: "\(raw[..<dotIndex])Z")
    }

    private static func openCodeLastActivity(cwd: String?) -> Date? {
        guard let cwd, let safe = safeSQLPath(cwd) else { return nil }
        let query = "SELECT MAX(time_updated) FROM session WHERE directory='\(safe)';"
        guard let raw = OpenCodeUsageClient.queryValue(query), let ms = Double(raw), ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    private static func claudeChatTitle(command: String, cwd: String?, startTime: Date? = nil) -> String? {
        newestClaudeSession(command: command, cwd: cwd, nearStart: startTime).flatMap(claudeTitle(of:))
    }

    static func claudeTitle(fromSessionContents contents: String) -> String? {
        parseClaudeSession(data: Data(contents.utf8)).title
    }

    // One agent resolved on its own, for the callers that have no sibling context. The scanner
    // assigns a whole project folder at once instead, so co-located agents stay distinct.
    private static func newestClaudeSession(command: String, cwd: String?, nearStart: Date? = nil) -> ResolvedSession? {
        let identity = ClaudeAgentIdentity(id: 0, command: command, cwd: cwd, startTime: nearStart)
        return assignClaudeSessions([identity])[identity.id]
    }

    // How far before a process's launch a session file may have been created and still be called
    // that process's own. Claude Code writes the file within moments of starting; the margin
    // absorbs scan latency and clock coarseness without reaching back to an unrelated session.
    private static let sessionStartMatchWindow: TimeInterval = 120

    private static func openCodeChatTitle(cwd: String?) -> String? {
        guard let cwd, let safe = safeSQLPath(cwd) else { return nil }
        let query = "SELECT title FROM session WHERE directory='\(safe)' AND title != '' ORDER BY time_updated DESC LIMIT 1;"
        return OpenCodeUsageClient.queryValue(query)
    }

    private static func newestFxSession(cwd: String?) -> (title: String?, lastActive: Date?)? {
        guard let cwd else { return nil }
        let path = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.fx/sessions/index.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = json["sessions"] as? [[String: Any]] else { return nil }
        var best: (title: String?, lastActive: Date?, updatedAtMs: Double)?
        for session in sessions where session["workspace_root"] as? String == cwd {
            let updatedAtMs = (session["updated_at_ms"] as? Double) ?? 0
            let title = (session["title"] as? String).flatMap {
                $0.isEmpty || $0 == "Untitled session" ? nil : $0
            }
            let lastActive = updatedAtMs > 0 ? Date(timeIntervalSince1970: updatedAtMs / 1000) : nil
            if best == nil || updatedAtMs > best!.updatedAtMs { best = (title, lastActive, updatedAtMs) }
        }
        return best.map { ($0.title, $0.lastActive) }
    }

    static func parseAntigravityConversationID(fromLsofOutput output: String) -> String? {
        let pattern = #"/\.gemini/antigravity-cli/(?:(conversations)|(brain))/([0-9a-fA-F]{8}-[0-9a-fA-F-]{27,36})(?:\.db|/|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        var brainMatch: String?
        for rawLine in output.split(separator: "\n") where rawLine.hasPrefix("n") {
            let path = String(rawLine.dropFirst())
            let range = NSRange(path.startIndex..<path.endIndex, in: path)
            guard let match = regex.firstMatch(in: path, range: range),
                  let cidRange = Range(match.range(at: 3), in: path) else { continue }
            let cid = String(path[cidRange])
            if match.range(at: 1).location != NSNotFound {
                return cid
            }
            if brainMatch == nil {
                brainMatch = cid
            }
        }
        return brainMatch
    }

    private static func antigravityConversationID(forPID pid: Int32) -> String? {
        guard pid > 0,
              let output = Shell.output("/usr/sbin/lsof", ["-nP", "-Fn", "-p", String(pid)]) else {
            return nil
        }
        return parseAntigravityConversationID(fromLsofOutput: output)
    }

    /// A resolved Antigravity conversation, carrying title, last-activity and transcript path so
    /// ActiveAgentScanner resolves lsof, history.jsonl, and conversation_summaries.db once per PID.
    struct AntigravitySession: Sendable, Equatable {
        let title: String?
        let lastActive: Date?
        let transcriptPath: String?
    }

    static func antigravitySession(cwd: String?, pid: Int32? = nil) -> AntigravitySession? {
        newestAntigravitySession(cwd: cwd, pid: pid)
    }

    private static func newestAntigravitySession(cwd: String?, pid: Int32? = nil) -> AntigravitySession? {
        let base = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.gemini/antigravity-cli"
        let pidConversation = pid.flatMap(antigravityConversationID(forPID:))

        var latestTimestamp: [String: Double] = [:]
        var renameTitle: [String: String] = [:]
        if let contents = try? String(contentsOfFile: "\(base)/history.jsonl", encoding: .utf8) {
            for line in contents.split(separator: "\n") {
                guard let data = line.data(using: .utf8),
                      let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let conversation = entry["conversationId"] as? String else { continue }
                let matchesWorkspace = cwd != nil && entry["workspace"] as? String == cwd
                if matchesWorkspace || conversation == pidConversation {
                    let timestamp = (entry["timestamp"] as? Double) ?? 0
                    if timestamp > (latestTimestamp[conversation] ?? 0) { latestTimestamp[conversation] = timestamp }
                    if entry["type"] as? String == "slash_command",
                       let display = entry["display"] as? String, display.hasPrefix("/rename ") {
                        let name = display.dropFirst("/rename ".count).trimmingCharacters(in: .whitespaces)
                        if !name.isEmpty { renameTitle[conversation] = name }
                    }
                }
            }
        }

        guard let conversation = pidConversation ?? latestTimestamp.max(by: { $0.value < $1.value })?.key else {
            return nil
        }

        let title = renameTitle[conversation] ?? antigravitySummaryTitle(conversation: conversation)
        let dbModified = (try? FileManager.default.attributesOfItem(
            atPath: "\(base)/conversations/\(conversation).db")[.modificationDate]) as? Date
        let historyActivity = latestTimestamp[conversation].flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil }
        let transcriptCandidates = [
            "\(base)/brain/\(conversation)/.system_generated/logs/transcript_full.jsonl",
            "\(base)/brain/\(conversation)/.system_generated/logs/transcript.jsonl"
        ]
        let transcriptPath = transcriptCandidates.first { FileManager.default.fileExists(atPath: $0) }
        return AntigravitySession(
            title: title,
            lastActive: dbModified ?? historyActivity,
            transcriptPath: transcriptPath
        )
    }

    private static func antigravitySummaryTitle(conversation: String) -> String? {
        guard conversation.range(of: "^[0-9a-fA-F-]+$", options: .regularExpression) != nil else { return nil }
        let db = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.gemini/antigravity-cli/conversation_summaries.db"
        guard FileManager.default.fileExists(atPath: db) else { return nil }
        let query = "SELECT title, preview FROM conversation_summaries WHERE conversation_id = '\(conversation)' LIMIT 1;"
        guard let raw = Shell.output("/usr/bin/sqlite3", ["-readonly", "-separator", "\u{1f}", db, query]) else { return nil }
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\u{1f}")
        let title = parts.first.flatMap { $0.isEmpty ? nil : $0 }
        let preview = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
        return title ?? preview
    }

    /// Resolved tmux location for an agent running inside a tmux pane, including the attached
    /// client so click-to-focus can select the tmux pane and then focus the terminal tab hosting it.
    struct TmuxRoute: Hashable, Sendable {
        let socket: String
        let windowID: String
        let paneID: String
        let clientPID: Int32
        let clientTTY: String?
    }

    struct ResolvedHost: Equatable, Sendable {
        let app: HostApp
        let processID: Int32
        let viaTmux: Bool
        let tmuxRoute: TmuxRoute?
    }

    struct RexEnvironment: Equatable, Sendable {
        let blockID: String
        let server: String?
    }

    // Walks the process ancestry for the hosting app. Returns the PID too: two builds of a
    // terminal share a bundle identifier, so identity alone cannot pick the right copy.
    //
    // tmux breaks the ancestry: a pane's processes descend from the detached tmux *server*
    // (parented to launchd), not from the terminal displaying them. When the walk reaches
    // the server, `terminalTTY` (the pane's tty) lets us ask tmux which client is attached
    // to this pane's session and resume from there — that client does descend from the
    // real terminal app.
    // `viaTmux` marks a host reached by hopping through the tmux server. Such a host can change
    // without the agent's PID changing (detach/reattach from another terminal), so the caller
    // must re-resolve it rather than trust a cached value.
    static func hostApp(ofPID pid: Int32, terminalTTY: String? = nil) -> ResolvedHost? {
        var current = pid
        for _ in 0..<8 {
            // `-ww` keeps macOS `ps` from truncating long app paths (such as Rex Server.app or
            // nested editor bundles) at 80 columns when stdout is not a TTY.
            guard let output = Shell.output("/bin/ps", ["-ww", "-o", "ppid=,comm=", "-p", "\(current)"]) else { return nil }
            let parts = output.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard parts.count == 2, let ppid = Int32(parts[0]) else { return nil }
            let comm = String(parts[1]).lowercased()
            if let app = HostApp.match(comm: comm) {
                return ResolvedHost(app: app, processID: current, viaTmux: false, tmuxRoute: nil)
            }
            if comm.contains("tmux") {
                return tmuxClientHostApp(paneTTY: terminalTTY, serverPID: current)
            }
            if ppid <= 1 { return nil }
            current = ppid
        }
        return nil
    }

    // Resolves the terminal hosting a tmux pane by finding a client attached to the pane's
    // session and walking up from that client's process. Best effort: it needs a client
    // currently attached (a detached session isn't shown anywhere to focus) and the tmux
    // binary present in a standard location.
    private static func tmuxClientHostApp(paneTTY: String?, serverPID: Int32) -> ResolvedHost? {
        guard let paneTTY,
              let tmux = tmuxBinary(),
              let socket = tmuxSocket(serverPID: serverPID) else { return nil }
        let wantedTTY = normalizedTTY(paneTTY)

        guard let paneRow = tmuxColumns(tmux, socket, ["list-panes", "-a", "-F", "#{pane_tty}\t#{session_name}\t#{window_id}\t#{pane_id}"], count: 4)
            .first(where: { normalizedTTY($0[0]) == wantedTTY }) else { return nil }
        let session = paneRow[1]
        let windowID = paneRow[2]
        let paneID = paneRow[3]

        for clientRow in tmuxColumns(tmux, socket, ["list-clients", "-F", "#{session_name}\t#{client_pid}\t#{client_tty}"], count: 3)
        where clientRow[0] == session {
            // The client process is itself named `tmux`, so start one level up to avoid
            // re-detecting tmux and looping; its parent chain descends from the terminal.
            guard let pid = Int32(clientRow[1]), let parent = parentPID(ofPID: pid) else { continue }
            if let resolved = hostApp(ofPID: parent) {
                let clientTTY = clientRow[2].isEmpty ? nil : clientRow[2]
                let route = TmuxRoute(
                    socket: socket,
                    windowID: windowID,
                    paneID: paneID,
                    clientPID: pid,
                    clientTTY: clientTTY
                )
                return ResolvedHost(app: resolved.app, processID: resolved.processID, viaTmux: true, tmuxRoute: route)
            }
        }
        return nil
    }

    // Splits a tab-separated tmux `-F` listing into fixed-width rows. The server is targeted
    // by its own socket so a custom `-L`/`-S` server resolves like the default one.
    private static func tmuxColumns(_ tmux: String, _ socket: String, _ args: [String], count: Int) -> [[String]] {
        guard let output = Shell.output(tmux, ["-S", socket] + args) else { return [] }
        return output.split(separator: "\n").compactMap { line in
            let cols = line.split(separator: "\t", maxSplits: count - 1, omittingEmptySubsequences: false).map(String.init)
            return cols.count == count ? cols : nil
        }
    }

    static func tmuxBinary() -> String? {
        ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/opt/local/bin/tmux", "/usr/bin/tmux"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func rexEnvironment(ofPID pid: Int32) -> RexEnvironment? {
        guard let commandOutput = Shell.output("/bin/ps", ["-ww", "-p", String(pid), "-o", "command="]),
              let envOutput = Shell.output("/bin/ps", ["-ww", "-E", "-p", String(pid), "-o", "command="]) else {
            return nil
        }
        return rexEnvironment(fromPSOutput: envOutput, commandOutput: commandOutput)
    }

    // Reads REX_BLOCK (and optional REX_SERVER) strictly from the environment suffix appended by
    // `ps -ww -E` after argv (`ps -ww`). When macOS hides the environment (SIP/hardened runtime),
    // both outputs are identical and this returns nil rather than misreading argv prompt text.
    static func rexEnvironment(fromPSOutput output: String, commandOutput: String) -> RexEnvironment? {
        let trimmedOutput = output.trimmingCharacters(in: CharacterSet.newlines)
        let trimmedCommand = commandOutput.trimmingCharacters(in: CharacterSet.newlines)
        guard !trimmedCommand.isEmpty, trimmedOutput.hasPrefix(trimmedCommand) else { return nil }
        let suffix = trimmedOutput.dropFirst(trimmedCommand.count)
        guard let first = suffix.first, first.isWhitespace else { return nil }

        var blockID: String?
        var server: String?
        for token in suffix.split(whereSeparator: { $0.isWhitespace }).reversed() {
            if blockID == nil, token.hasPrefix("REX_BLOCK=") {
                let candidate = String(token.dropFirst("REX_BLOCK=".count))
                if isSafeRexBlock(candidate) {
                    blockID = candidate
                }
            } else if server == nil, token.hasPrefix("REX_SERVER=") {
                let candidate = String(token.dropFirst("REX_SERVER=".count))
                if isSafeRexServer(candidate) {
                    server = candidate
                }
            }
            if blockID != nil, server != nil { break }
        }
        guard let blockID else { return nil }
        return RexEnvironment(blockID: blockID, server: server)
    }

    static func isSafeRexBlock(_ value: String) -> Bool {
        value.range(of: #"^block:[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
    }

    static func isSafeRexServer(_ value: String) -> Bool {
        !value.isEmpty
            && !value.hasPrefix("-")
            && !value.contains(where: { $0.isWhitespace || $0.isNewline })
    }

    // The server's listening socket, read from its open unix-domain sockets so `-S` can
    // target this exact server rather than assuming the default socket path.
    private static func tmuxSocket(serverPID: Int32) -> String? {
        guard let output = Shell.output("/usr/sbin/lsof", ["-a", "-p", "\(serverPID)", "-U", "-Fn"]) else { return nil }
        for line in output.split(separator: "\n") where line.hasPrefix("n") {
            let path = String(line.dropFirst())
            if path.contains("/tmux-") { return path }
        }
        return nil
    }

    private static func parentPID(ofPID pid: Int32) -> Int32? {
        guard let output = Shell.output("/bin/ps", ["-o", "ppid=", "-p", "\(pid)"]) else { return nil }
        return Int32(output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func normalizedTTY(_ tty: String) -> String {
        tty.hasPrefix("/dev/") ? String(tty.dropFirst(5)) : tty
    }

    static func workingDirectory(ofPID pid: Int32) -> String? {
        guard let output = Shell.output("/usr/sbin/lsof", ["-a", "-p", "\(pid)", "-d", "cwd", "-Fn"]) else { return nil }
        // -Fn output lists fields prefixed by a type char; the cwd path is on an "n" line.
        for line in output.split(separator: "\n") where line.hasPrefix("n") {
            let path = String(line.dropFirst())
            if !path.isEmpty { return path }
        }
        return nil
    }

    static func workingDirectory(fromCommand command: String) -> String? {
        // 1. Daemon embeds an explicit "cwd":"/abs/path" JSON fragment.
        if let cwd = firstMatch(in: command, pattern: #""cwd"\s*:\s*"([^"]+)""#) {
            return cwd
        }
        // 2. A --resume / session-file path lives under ~/.claude/projects/<encoded-cwd>/,
        //    where the dir name encodes the cwd with path separators turned into dashes.
        if let encoded = firstMatch(in: command, pattern: #"/\.claude/projects/([^/\s]+)/"#) {
            // The folder name replaces every non-alphanumeric with a dash, so this decode is
            // lossy: "my-app" and "my/app" both become "my-app". Only trust it when the
            // decoded path actually exists; otherwise leave cwd to `lsof`.
            let decoded = "/" + encoded.drop(while: { $0 == "-" }).split(separator: "-").joined(separator: "/")
            if FileManager.default.fileExists(atPath: decoded) {
                return decoded
            }
        }
        return nil
    }

    // `root` is only passed by tests, which cannot write into the real projects folder.
    private static func projectDir(_ cwd: String, root: String? = nil) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(root ?? "\(home)/.claude/projects")/\(projectFolderName(cwd))"
    }

    // Mirrors Claude Code's own naming: one dash per non-alphanumeric UTF-16 unit, and names over
    // 200 units are cut and suffixed with its 32-bit string hash in base 36.
    static func projectFolderName(_ cwd: String) -> String {
        let encoded = cwd.unicodeScalars.map { scalar in
            scalar.isASCII && CharacterSet.alphanumerics.contains(scalar) ? String(scalar) : String(repeating: "-", count: scalar.utf16.count)
        }.joined()
        guard encoded.count > 200 else {
            return encoded
        }
        let hash = cwd.utf16.reduce(Int32(0)) { $0 &* 31 &+ Int32($1) }
        return "\(encoded.prefix(200))-\(String(Int64(hash).magnitude, radix: 36))"
    }

    private static func modifiedDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
    }

    private static func creationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.creationDate]) as? Date
    }

    private static func safeSQLPath(_ value: String) -> String? {
        guard value.hasPrefix("/"), !value.contains("'") else { return nil }
        return value
    }

    private nonisolated(unsafe) static var regexCache: [String: NSRegularExpression] = [:]
    private static let regexCacheLock = NSLock()

    private static func firstMatch(in text: String, pattern: String) -> String? {
        let regex: NSRegularExpression
        regexCacheLock.lock()
        let cached = regexCache[pattern]
        regexCacheLock.unlock()
        if let cached {
            regex = cached
        } else {
            guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }
            regexCacheLock.lock()
            regexCache[pattern] = compiled
            regexCacheLock.unlock()
            regex = compiled
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let captured = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[captured])
    }

    private static func openCodeSessionUsage(cwd: String?) -> AgentSessionUsage? {
        guard let cwd, let safe = safeSQLPath(cwd) else { return nil }
        let query = """
        SELECT cost, tokens_input, tokens_output \
        FROM session \
        WHERE directory='\(safe)' \
        ORDER BY time_updated DESC LIMIT 1;
        """
        guard let raw = OpenCodeUsageClient.queryValue(query),
              !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 3,
              let tokensInput = Int(parts[1]),
              let tokensOutput = Int(parts[2]) else { return nil }
        let cost = optionalNumber(parts[0])
        return AgentSessionUsage(cost: cost, tokensInput: tokensInput, tokensOutput: tokensOutput)
    }

    private static func piSessionUsage(cwd: String?) -> AgentSessionUsage? {
        guard let cwd else { return nil }
        guard let session = PiUsageClient.latestSession(cwd: cwd) else { return nil }
        return PiUsageClient.sessionUsage(path: session.path)
    }

    private static func claudeSessionUsage(command: String, cwd: String?, startTime: Date? = nil) -> AgentSessionUsage? {
        guard let session = newestClaudeSession(command: command, cwd: cwd, nearStart: startTime) else { return nil }

        return claudeSession(at: session.path, modified: session.modified)?.usage
    }

    // Extracted for testing; the parse lives in parseClaudeSession.
    static func claudeUsage(fromJSONLData data: Data) -> AgentSessionUsage? {
        parseClaudeSession(data: data).usage
    }

    private static func optionalNumber(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : Double(trimmed)
    }
}

// A host application Toki can name and activate. Single source of truth so the display
// name and bundle id can't drift apart (they were two switches keyed on a magic string).
struct HostApp: Hashable, Sendable {
    let displayName: String
    let bundleID: String
    let matchers: [String]

    static let iTerm = HostApp(
        displayName: "iTerm", bundleID: "com.googlecode.iterm2", matchers: ["iterm"]
    )
    static let ghostty = HostApp(
        displayName: "Ghostty", bundleID: "com.mitchellh.ghostty", matchers: ["ghostty"]
    )
    // Rex spawns terminal blocks from its background Rex Server.app daemon (LSUIElement) while
    // the visible GUI lives in Rex.app under `com.superlogical.rex`. Matching either bundle lets
    // discovery attribute the agent to Rex and activation fall through to the GUI app.
    static let rex = HostApp(
        displayName: "Rex",
        bundleID: "com.superlogical.rex",
        matchers: ["com.superlogical.rex", "rex server.app/contents/macos/rex", "rex.app/contents/macos/rex"]
    )
    static let terminal = HostApp(
        displayName: "Terminal", bundleID: "com.apple.Terminal", matchers: ["terminal"]
    )
    // Matched on the bundle executable, which is `zed` on every release channel, rather than the
    // bundle name: Preview and Nightly ship under their own names and their own bundle ids, and
    // navigation resolves the running copy by PID before it ever falls back to this one.
    static let zed = HostApp(
        displayName: "Zed", bundleID: "dev.zed.Zed", matchers: [".app/contents/macos/zed"]
    )
    static let t3Code = HostApp(
        displayName: "T3 Code", bundleID: "com.t3tools.t3code", matchers: [".app/contents/macos/t3 code"]
    )

    private static let all: [HostApp] = [
        HostApp(displayName: "VS Code Insiders", bundleID: "com.microsoft.VSCodeInsiders", matchers: ["code - insiders"]),
        HostApp(displayName: "VS Code", bundleID: "com.microsoft.VSCode", matchers: ["code helper", "visual studio code"]),
        HostApp(displayName: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", matchers: ["cursor"]),
        zed,
        t3Code,
        HostApp(displayName: "ChatGPT", bundleID: codexAppBundleIdentifier, matchers: ["chatgpt"]),
        iTerm,
        HostApp(displayName: "WezTerm", bundleID: "com.github.wez.wezterm", matchers: ["wezterm"]),
        HostApp(displayName: "Alacritty", bundleID: "org.alacritty", matchers: ["alacritty"]),
        HostApp(displayName: "kitty", bundleID: "net.kovidgoyal.kitty", matchers: ["kitty"]),
        ghostty,
        rex,
        terminal,
    ]

    static func match(comm: String) -> HostApp? {
        all.first { $0.matchers.contains { comm.contains($0) } }
    }

    /// Same earliest-matcher-wins precedence as `match(comm:)`, for callers
    /// holding a raw command they would otherwise lowercase a copy of.
    static func match(command: String) -> HostApp? {
        all.first { host in
            host.matchers.contains {
                command.range(of: $0, options: .caseInsensitive) != nil
            }
        }
    }
}
