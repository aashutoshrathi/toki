import Foundation

// appVersion is defined globally in the module

struct CodexUsageClient {
    let account: AccountConfig
    var allowsKeychain: Bool = true
    var allowsKeyCommands: Bool = true

    func snapshot() async throws -> AccountSnapshot {
        let payload = try await CodexAppServerClient.fetch(
            account: account,
            allowsKeychain: allowsKeychain,
            allowsKeyCommands: allowsKeyCommands
        )
        return try snapshot(from: payload)
    }

    // Authentication belongs to the selected Codex process. A file preflight here would reject
    // valid `keyring` and `auto` sessions before app-server gets the chance to resolve them, and
    // would make Toki handle an access token it never needs to see.
    func snapshot(from payload: CodexAppServerPayload) throws -> AccountSnapshot {
        let usage = CodexUsage(json: payload.usage ?? [:])
        let rateLimits = CodexRateLimits(json: payload.rateLimits ?? [:])
        guard usage.hasUsage || rateLimits.hasUsage else {
            throw LocalizedErrorMessage("Codex usage unavailable")
        }

        let primary: String
        if let rateLimitPrimary = rateLimits.primary {
            primary = rateLimitPrimary
        } else if let todayTokens = usage.todayTokens {
            primary = "\(formatCompact(todayTokens)) tokens today"
        } else if let lifetimeTokens = usage.summaryMetric("lifetime_tokens", "lifetimeTokens") {
            primary = "\(formatCompact(lifetimeTokens)) lifetime tokens"
        } else {
            primary = "Usage available"
        }

        return AccountSnapshot(
            id: account.id,
            name: account.name,
            provider: .codex,
            codexIdentity: CodexAccountInfo.identity(from: payload.account),
            codexHome: CodexAppServerClient.codexHomeDirectory(for: account),
            primary: primary,
            subtitle: rateLimits.subtitle ?? CodexAccountInfo.email(from: payload.account) ?? "OpenAI Codex usage",
            remainingRatio: rateLimits.remainingRatio,
            progressRatio: rateLimits.progressRatio,
            resetCreditsAvailable: rateLimits.resetCreditsAvailable,
            resetCreditExpiry: rateLimits.resetCreditExpiry,
            resetCreditGroups: [],
            resetCreditGrants: rateLimits.resetCreditGrants,
            metrics: rateLimits.metrics + usage.metrics,
            accountInfo: CodexAccountInfo.lines(from: payload.account)
                + Self.binaryInfoLines(payload.binarySource),
            primaryWindow: rateLimits.primaryWindow,
            secondaryWindow: rateLimits.secondaryWindow
        )
    }

    private static func binaryInfoLines(_ binary: CodexBinary?) -> [MetricLine] {
        guard let binary else { return [] }
        return [MetricLine(label: "Codex CLI", value: binary.displayName)]
    }
}

enum CodexAppServerClient {
    private static let path = agentCommandSearchPath
    private final class RecoveryState: @unchecked Sendable {
        let lock = NSLock()
        var lastAttempt = Date.distantPast
        var lastRefreshCallCompleted = false
    }
    private static let statesLock = NSLock()
    nonisolated(unsafe) private static var recoveryStates: [String: RecoveryState] = [:]

    private static func recoveryState(for home: String) -> RecoveryState {
        statesLock.lock()
        defer { statesLock.unlock() }
        let key = URL(fileURLWithPath: home).resolvingSymlinksInPath().standardizedFileURL.path
        if let state = recoveryStates[key] { return state }
        let state = RecoveryState()
        recoveryStates[key] = state
        return state
    }

    // Resolve once per fetch/reset and thread the result through, so the optional account-info line
    // can't disagree with the fetch if install state changes mid-refresh. Nothing usable found is a
    // real error thrown before anything is spawned, naming both fixes.
    private static func resolvedBinary(loadLoginProfile: Bool = true) async throws -> CodexBinary {
        guard let binary = try await CodexBinaryResolver.resolve(loadLoginProfile: loadLoginProfile) else {
            throw LocalizedErrorMessage(CodexBinaryResolver.notFoundMessage)
        }
        DiagnosticLogger.shared.record(
            .info,
            component: "usage",
            code: "codex_binary_source",
            detail: "source=\(binary.sourceTag) executable=\(binary.executablePath)"
        )
        return binary
    }

    typealias Transport = (AccountConfig, CodexBinary, [(id: Int, method: String, params: String)], Int, Int) throws -> (results: [Int: Any], errors: [String], rpcErrors: [Int: [String: Any]])

    static func hasFileOnlyAuth(
        for account: AccountConfig,
        managedConfigPaths: [String] = ["/etc/codex/requirements.toml", "/etc/codex/managed_config.toml"]
    ) -> Bool {
        let home = codexHomeDirectory(for: account)
        let authFile = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("auth.json").path
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: authFile)),
              !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              hasAuthMaterial(in: json) else {
            return false
        }
        let configFiles = [URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("config.toml").path]
            + managedConfigPaths
        for configFile in configFiles {
            guard let configText = try? String(contentsOfFile: configFile, encoding: .utf8) else { continue }
            for key in ["cli_auth_credentials_store", "cli_auth_credentials_store_mode"] {
                if let store = parseTopLevelTOMLString(key: key, in: configText),
                   store.lowercased() == "keyring" {
                    return false
                }
            }
        }
        return true
    }

    private static func hasAuthMaterial(in json: [String: Any]) -> Bool {
        if let apiKey = json["OPENAI_API_KEY"] as? String,
           !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if let tokens = json["tokens"] as? [String: Any] {
            for key in ["access_token", "refresh_token", "id_token"] {
                if let str = tokens[key] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return true
                }
            }
        }
        return false
    }

    static func parseTopLevelTOMLString(key targetKey: String, in text: String) -> String? {
        var inTable = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = stripTOMLComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                inTable = true
                continue
            }
            if inTable { continue }
            guard let eqIndex = line.firstIndex(of: "=") else { continue }
            let rawKey = line[..<eqIndex].trimmingCharacters(in: .whitespaces)
            let key: String
            if (rawKey.hasPrefix("\"") && rawKey.hasSuffix("\"") && rawKey.count >= 2)
                || (rawKey.hasPrefix("'") && rawKey.hasSuffix("'") && rawKey.count >= 2) {
                key = String(rawKey.dropFirst().dropLast())
            } else {
                key = rawKey
            }
            guard key == targetKey else { continue }
            let rawValue = line[line.index(after: eqIndex)...].trimmingCharacters(in: .whitespaces)
            if (rawValue.hasPrefix("\"") && rawValue.hasSuffix("\"") && rawValue.count >= 2)
                || (rawValue.hasPrefix("'") && rawValue.hasSuffix("'") && rawValue.count >= 2) {
                return String(rawValue.dropFirst().dropLast())
            }
            return rawValue
        }
        return nil
    }

    private static func stripTOMLComment(_ line: String) -> String {
        var quote: Character?
        var escaped = false
        var result = ""
        for ch in line {
            if let q = quote {
                result.append(ch)
                if q == "\"" && escaped {
                    escaped = false
                } else if q == "\"" && ch == "\\" {
                    escaped = true
                } else if ch == q {
                    quote = nil
                }
            } else {
                if ch == "#" { break }
                if ch == "\"" || ch == "'" { quote = ch }
                result.append(ch)
            }
        }
        return result
    }

    static func fetch(
        account: AccountConfig,
        allowsKeychain: Bool = true,
        allowsKeyCommands: Bool = true
    ) async throws -> CodexAppServerPayload {
        if !allowsKeychain && !hasFileOnlyAuth(for: account) {
            throw CredentialAccessRestrictedError(
                reason: "Codex Keychain access is blocked in standalone mode; open Toki.app or pass --allow-keychain."
            )
        }
        let binary = try await resolvedBinary(loadLoginProfile: allowsKeyCommands)
        return try fetch(account: account, binary: binary) { account, binary, requests, pollSeconds, timeoutSeconds in
            try call(
                account: account,
                binary: binary,
                requests: requests,
                pollSeconds: pollSeconds,
                timeoutSeconds: timeoutSeconds,
                forceFileCredentials: !allowsKeychain,
                loadLoginProfile: allowsKeyCommands
            )
        }
    }

    static func fetch(account: AccountConfig, binary: CodexBinary, transport: Transport) throws -> CodexAppServerPayload {
        let requests = [
            (id: 2, method: "account/usage/read", params: "null"),
            (id: 3, method: "account/rateLimits/read", params: "null"),
            (id: 4, method: "account/read", params: #"{"refreshToken":false}"#)
        ]
        var responses = try transport(account, binary, requests, 10, 20)
        if let error = responses.rpcErrors[3],
           isBackendUnauthorized(error),
           let signedIn = responses.results[4] as? [String: Any],
           let accountInfo = signedIn["account"] as? [String: Any],
           accountInfo["type"] as? String == "chatgpt" {
            let state = recoveryState(for: codexHomeDirectory(for: account))
            try state.lock.withLock {
                guard Date().timeIntervalSince(state.lastAttempt) >= 60 else {
                    guard state.lastRefreshCallCompleted else {
                        throw LocalizedErrorMessage("Codex account check failed recently. Open Codex to sign in, then try again later.")
                    }
                    return
                }
                state.lastAttempt = Date()
                state.lastRefreshCallCompleted = false
                let refreshed: (results: [Int: Any], errors: [String], rpcErrors: [Int: [String: Any]])
                do {
                    refreshed = try transport(account, binary, [(id: 2, method: "account/read", params: #"{"refreshToken":true}"#)], 25, 30)
                } catch {
                    throw LocalizedErrorMessage("Codex couldn't complete its account check. Open Codex and try again.")
                }
                guard refreshed.rpcErrors[2] == nil,
                      let result = refreshed.results[2] as? [String: Any],
                      let renewedAccount = result["account"] as? [String: Any],
                      renewedAccount["type"] as? String == "chatgpt" else {
                    throw LocalizedErrorMessage("Codex didn't return a signed-in account. Open Codex and try again.")
                }
                state.lastRefreshCallCompleted = true
            }
            responses = try transport(account, binary, requests, 10, 20)
        }

        var payload = CodexAppServerPayload()
        payload.binarySource = binary
        payload.usage = responses.results[2]
        payload.rateLimits = responses.results[3]
        payload.account = responses.results[4]

        // A successful account/rateLimits/read always returns a rate_limits object per the
        // app-server schema (only primary/secondary within it are optional) - a missing
        // response here means the call itself failed or timed out. Surface that as an error
        // instead of silently falling back to usage's raw token count, which is exactly the
        // degraded display this fix exists to prevent.
        if payload.rateLimits == nil {
            if let error = responses.rpcErrors[3] {
                let message = error["message"] as? String ?? "Codex rate limits unavailable"
                if error["code"] as? Int == -32600,
                   message == "codex account authentication required to read rate limits" {
                    throw LocalizedErrorMessage("Codex is signed out. Open Codex to sign in.")
                }
                let code = (error["code"] as? Int).map { " (RPC \($0))" } ?? ""
                throw LocalizedErrorMessage("Codex rate limits: \(message)\(code)")
            }
            throw LocalizedErrorMessage(responses.errors.first ?? "Codex app-server did not return rate limits")
        }
        return payload
    }

    static func isBackendUnauthorized(_ error: [String: Any]) -> Bool {
        guard error["code"] as? Int == -32603,
              let message = error["message"] as? String,
              message.hasPrefix("failed to fetch codex rate limits: GET "),
              message.contains("/backend-api/wham/usage failed: 401 Unauthorized") else { return false }
        return true
    }

    // Provider discovery must ask Codex whether its selected credential store is signed in.
    // Looking for auth.json cannot distinguish a missing login from a valid macOS Keychain login.
    static func readAccount(account: AccountConfig) async throws -> Any {
        let binary = try await resolvedBinary()
        let responses = try call(
            account: account,
            binary: binary,
            requests: [(id: 2, method: "account/read", params: #"{"refreshToken":false}"#)]
        )
        guard let account = responses.results[2] else {
            throw LocalizedErrorMessage(responses.errors.first ?? "Codex app-server did not return an account")
        }
        return account
    }

    typealias SessionFactory = (AccountConfig, CodexBinary) throws -> any CodexAppServerSession

    static func consumeRateLimitResetCredit(
        account: AccountConfig,
        expectedIdentity: String? = nil,
        creditID: String?,
        condition: AutoRedeemCondition?,
        sessionFactory: SessionFactory? = nil,
        binaryOverride: CodexBinary? = nil
    ) async throws -> RedeemedReset {
        guard let expectedIdentity, !expectedIdentity.isEmpty else {
            throw ResetNotAttempted(reason: "Codex account identity is unavailable, so no reset was redeemed.")
        }

        let binary: CodexBinary
        if let suppliedBinary = binaryOverride {
            binary = suppliedBinary
        } else {
            do {
                binary = try await resolvedBinary()
            } catch {
                throw ResetNotAttempted(reason: error.localizedDescription, underlyingError: error)
            }
        }

        let session: any CodexAppServerSession
        do {
            session = try (sessionFactory ?? { account, binary in
                try CodexAppServerProcessSession(account: account, binary: binary, path: path)
            })(account, binary)
        } catch {
            throw ResetNotAttempted(reason: error.localizedDescription, underlyingError: error)
        }
        defer { session.close() }

        let liveAccount: [String: Any]
        do {
            liveAccount = try accountInfo(
                from: session.request(
                    id: 2,
                    method: "account/read",
                    params: #"{"refreshToken":false}"#,
                    timeout: TimeInterval(consumePollSeconds)
                )
            )
            guard let liveIdentity = CodexAccountInfo.identity(from: liveAccount), liveIdentity == expectedIdentity else {
                throw ResetNotAttempted(reason: "The live Codex account no longer matches this account, so no reset was redeemed.")
            }
        } catch let error as ResetNotAttempted {
            throw error
        } catch {
            throw ResetNotAttempted(reason: error.localizedDescription, underlyingError: error)
        }

        let live: CodexRateLimits
        do {
            let response = try session.request(id: 3, method: "account/rateLimits/read", params: "null", timeout: TimeInterval(consumePollSeconds))
            guard let rateLimits = try result(from: response) else {
                throw LocalizedErrorMessage("Couldn't confirm a Codex reset is available, so none was redeemed.")
            }
            live = CodexRateLimits(json: rateLimits)
            guard live.resetCreditsAvailable > 0 else {
                throw LocalizedErrorMessage("Codex reports no reset available right now, so none was redeemed.")
            }
        } catch let error as ResetNotAttempted {
            throw error
        } catch {
            throw ResetNotAttempted(reason: error.localizedDescription, underlyingError: error)
        }

        let sanitizedCreditID = Self.codexCreditID(creditID)
        if let sanitizedCreditID, live.hasCreditDetails {
            guard live.resetCreditGrants.contains(where: { $0.redemptionID == sanitizedCreditID }) else {
                throw ResetNotAttempted(reason: "The selected reset is no longer available to redeem.")
            }
        }
        let selectedCreditID = sanitizedCreditID
            ?? (creditID == nil ? live.resetCreditGrants.first?.redemptionID : nil)
        let creditExpiry = selectedCreditID.flatMap { selected in
            live.resetCreditGrants.first(where: { $0.redemptionID == selected })?.expiry
        }
        if let condition,
           !autoRedeemConditionHolds(
               condition,
               weeklyWindow: weeklyQuotaWindow(among: [live.primaryWindow, live.secondaryWindow].compactMap { $0 }),
               soonestExpiry: selectedCreditID == nil ? live.resetCreditExpiry : creditExpiry,
               now: Date()
           ) {
            throw ResetNotAttempted(reason: "The auto-redeem trigger no longer holds on live data, so no reset was redeemed.")
        }
        var params: [String: Any] = ["idempotencyKey": UUID().uuidString]
        if let creditID = selectedCreditID {
            params["creditId"] = creditID
        }
        let paramsData = try JSONSerialization.data(withJSONObject: params)
        let paramsString = String(data: paramsData, encoding: .utf8) ?? "{}"

        var lastError: String?
        for attempt in 1...consumeAttempts {
            if attempt > 1 {
                do {
                    let retryAccount = try accountInfo(
                        from: session.request(
                            id: 4 + attempt,
                            method: "account/read",
                            params: #"{"refreshToken":false}"#,
                            timeout: TimeInterval(consumePollSeconds)
                        )
                    )
                    guard CodexAccountInfo.identity(from: retryAccount) == expectedIdentity else {
                        throw LocalizedErrorMessage("The live Codex account changed while confirming the reset. It may still have been redeemed, so Toki is reading your usage again before you retry.")
                    }
                } catch {
                    lastError = error.localizedDescription
                    break
                }
            }
            do {
                let response = try session.request(
                    id: 10 + attempt,
                    method: "account/rateLimitResetCredit/consume",
                    params: paramsString,
                    timeout: TimeInterval(consumePollSeconds)
                )
                guard let result = try result(from: response),
                      let resultData = result as? [String: Any],
                      let outcome = resultData["outcome"] as? String else {
                    throw LocalizedErrorMessage("Codex did not confirm the reset.")
                }
                return RedeemedReset(
                    outcome: outcome,
                    creditExpiry: creditExpiry,
                    creditID: selectedCreditID
                )
            } catch {
                lastError = error.localizedDescription
            }
            DiagnosticLogger.shared.record(
                .error,
                component: "reset",
                code: "codex_consume_unconfirmed",
                detail: "attempt=\(attempt) error=\(lastError ?? "no response")"
            )
        }
        throw LocalizedErrorMessage("Codex did not confirm the reset. It may still have been redeemed, so Toki is reading your usage again before you retry.")
    }

    private static func codexCreditID(_ creditID: String?) -> String? {
        guard let creditID, !creditID.isEmpty else { return nil }
        // Legacy callers used this display ID. New callers pass redemptionID only.
        if creditID == "codex-reset" { return nil }
        return creditID
    }

    private static func accountInfo(from response: CodexRPCResponse) throws -> [String: Any] {
        guard let result = try result(from: response) as? [String: Any],
              result["account"] as? [String: Any] != nil else {
            throw LocalizedErrorMessage("Codex did not return a signed-in account")
        }
        return result
    }

    private static func result(from response: CodexRPCResponse) throws -> Any? {
        if let error = response.error {
            throw LocalizedErrorMessage(error["message"] as? String ?? "Codex app-server request failed")
        }
        return response.result
    }

    private static let consumeAttempts = 2
    private static let consumePollSeconds = 45

    // codex app-server has no per-request account parameter - it always acts on whichever
    // session CODEX_HOME points at (default ~/.codex). Deriving CODEX_HOME from the
    // account's configured codexAuthPath keeps multi-account setups scoped to the right
    // session instead of silently acting on the CLI's default one - most load-bearing for
    // consumeRateLimitResetCredit, since a reset credit is a limited resource.
    static func codexHomeDirectory(for account: AccountConfig) -> String {
        let authPath = expandedPath(account.codexAuthPath ?? "~/.codex/auth.json")
        return (authPath as NSString).deletingLastPathComponent
    }

    // A symlinked home, or a path that differs only in case on APFS, is still the same login.
    static func sameHome(_ first: AccountConfig, _ second: AccountConfig) -> Bool {
        let homes = [first, second].map { codexHomeDirectory(for: $0) }
        return sameHome(homes[0], homes[1])
    }

    // Path-based comparison for an already-resolved home, so a running session's CODEX_HOME can
    // be matched against a configured account without reconstructing an AccountConfig.
    static func sameHome(_ firstPath: String?, _ secondPath: String?) -> Bool {
        guard let firstPath, let secondPath, !firstPath.isEmpty, !secondPath.isEmpty else { return false }
        let homes = [firstPath, secondPath].map { expandedPath($0) }
        guard homes[0] != homes[1] else { return true }
        let identifiers = homes.map {
            try? URL(fileURLWithPath: $0).resolvingSymlinksInPath()
                .resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        }
        guard let firstIdentifier = identifiers[0], let secondIdentifier = identifiers[1] else { return false }
        return firstIdentifier.isEqual(secondIdentifier)
    }

    // Usage and rate-limit reads each round-trip to OpenAI's backend, so a fixed short
    // sleep would race them - rateLimits can lose that race while usage (often served from a
    // faster path) wins, silently degrading the display to raw tokens. Poll for every expected
    // response id instead, exiting as soon as they've all arrived (bounded by a 0.4s handshake
    // plus `pollSeconds`). A reset gets a much longer budget than a read: killing app-server while
    // the consume is in flight can still spend the credit on OpenAI's side.
    //
    // Keep stdin open until all replies arrive: app-server exits on EOF even with requests
    // in flight. Holding the FIFO open avoids a sleeping feeder delaying pipeline cleanup.
    private static func call(
        account: AccountConfig,
        binary: CodexBinary,
        requests: [(id: Int, method: String, params: String)],
        pollSeconds: Int = 10,
        timeoutSeconds: Int? = nil,
        forceFileCredentials: Bool = false,
        loadLoginProfile: Bool = true
    ) throws -> (results: [Int: Any], errors: [String], rpcErrors: [Int: [String: Any]]) {
        let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"Toki","version":"\#(appVersion)"},"capabilities":{"experimentalApi":true}}}"#
        let initialized = #"{"jsonrpc":"2.0","method":"initialized","params":null}"#
        let requestLines = requests.map { #"{"jsonrpc":"2.0","id":\#($0.id),"method":"\#($0.method)","params":\#($0.params)}"# }
        let printfArgs = requestLines.map { "'\(shellEscaped($0))'" }.joined(separator: " ")
        // Anchor the envelope id to the line start so an "id" nested in a result payload can't end
        // the poll early. app-server 0.165 omits "jsonrpc" from replies, so it is optional.
        let idChecks = requests.map { #"grep -qE '^\{("jsonrpc":"2.0",)?"id":\#($0.id)[,}]' "$__toki_out""# }.joined(separator: " && ")
        let codexHome = codexHomeDirectory(for: account)
        let storeFlag = forceFileCredentials ? #"-c 'cli_auth_credentials_store="file"' "# : ""

        let command = """
        __toki_out=$(mktemp -t toki_codex) || exit 1; \
        __toki_pid=''; \
        trap '[[ -n "$__toki_pid" ]] && kill $__toki_pid 2>/dev/null; rm -f "$__toki_out" "$__toki_out.in"' EXIT; \
        trap 'exit 1' TERM INT; \
        mkfifo -m 600 "$__toki_out.in" || exit 1; \
        exec {__toki_input}<> "$__toki_out.in" || exit 1; \
        CODEX_HOME='\(shellEscaped(codexHome))' PATH="\(path):$PATH" '\(shellEscaped(binary.executablePath))' app-server \(storeFlag)--stdio < "$__toki_out.in" > "$__toki_out" 2>&1 {__toki_input}>&- & \
        __toki_pid=$!; \
        printf '%s\\n' '\(shellEscaped(initialize))' >&$__toki_input; \
        sleep 0.2; \
        printf '%s\\n' '\(shellEscaped(initialized))' >&$__toki_input; \
        sleep 0.2; \
        printf '%s\\n' \(printfArgs) >&$__toki_input; \
        for ((__toki_i = 1; __toki_i <= \(pollSeconds * 10); __toki_i++)); do \
        sleep 0.1; \
        if \(idChecks); then break; fi; \
        kill -0 $__toki_pid 2>/dev/null || break; \
        done; \
        exec {__toki_input}>&-; \
        kill $__toki_pid 2>/dev/null; \
        wait $__toki_pid 2>/dev/null; \
        __toki_pid=''; \
        cat "$__toki_out"
        """

        let output = try SecretResolver.runShell(
            command,
            timeout: TimeInterval(timeoutSeconds ?? pollSeconds * 2),
            loadLoginProfile: loadLoginProfile
        )
        var results: [Int: Any] = [:]
        var errors: [String] = []
        var rpcErrors: [Int: [String: Any]] = [:]
        var unparsedLines: [String] = []

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = json["id"] as? Int else {
                unparsedLines.append(line)
                continue
            }

            if let error = json["error"] as? [String: Any] {
                let message = (error["message"] as? String) ?? "Codex app-server request \(id) failed"
                errors.append(message)
                rpcErrors[id] = error
                continue
            }

            if let result = json["result"], !(result is NSNull) {
                results[id] = result
            }
        }

        // No structured JSON-RPC error and no results usually means the selected codex itself
        // failed before speaking JSON-RPC (permission error, crash, app-server won't start) -
        // surface a sanitized snippet instead of the raw line (which could contain paths or system
        // info), prefixed with which source was selected so a corrupt app-bundled binary is
        // distinguishable from a broken PATH install.
        if errors.isEmpty, results.isEmpty, let firstUnparsed = unparsedLines.first {
            let source: String
            switch binary {
            case .pathInstall(let path): source = "Codex CLI at \(path)"
            case .appBundle: source = "Codex.app's bundled CLI"
            }
            errors.append("\(source) failed: \(firstUnparsed.prefix(200))")
        }

        return (results, errors, rpcErrors)
    }
}
