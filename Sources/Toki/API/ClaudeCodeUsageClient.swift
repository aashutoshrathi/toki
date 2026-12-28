import Foundation

struct ClaudeCodeUsageClient {
    let account: AccountConfig
    let labels: [AccountLabelConfig]
    let allowsKeychain: Bool
    let allowsKeyCommands: Bool

    init(
        account: AccountConfig,
        labels: [AccountLabelConfig],
        allowsKeychain: Bool = true,
        allowsKeyCommands: Bool = true
    ) {
        self.account = account
        self.labels = labels
        self.allowsKeychain = allowsKeychain
        self.allowsKeyCommands = allowsKeyCommands
    }

    func snapshots() async throws -> [AccountSnapshot] {
        let records = ClaudeCodeAccountDiscovery.discover(
            config: account,
            labels: labels,
            allowsKeychain: allowsKeychain,
            allowsKeyCommands: allowsKeyCommands
        )
        if records.isEmpty {
            return [try await snapshot(for: ClaudeCodeAccountDiscovery.fallbackRecord(
                config: account,
                labels: labels,
                allowsKeychain: allowsKeychain,
                allowsKeyCommands: allowsKeyCommands
            ))]
        }

        return await withTaskGroup(of: AccountSnapshot.self) { group in
            for record in records {
                group.addTask {
                    await snapshotOrError(for: record)
                }
            }

            var byID: [String: AccountSnapshot] = [:]
            for await snapshot in group {
                byID[snapshot.id] = snapshot
            }
            return records.compactMap { byID[$0.id] }
        }
    }

    private func snapshotOrError(for record: ClaudeCodeAccountRecord) async -> AccountSnapshot {
        do {
            return try await snapshot(for: record)
        } catch let expiry as ClaudeSignInExpiredError {
            DiagnosticLogger.shared.record(.info, component: "usage", code: "claude_sign_in_expired",
                                           detail: "account=\(SensitiveText.redactingEmails(record.email ?? record.id)) active=\(record.isActive)")
            return AccountSnapshot(
                id: record.id,
                name: record.displayName,
                provider: .claudeCode,
                primary: "Sign-in expired",
                subtitle: record.email ?? expiry.localizedDescription,
                remainingRatio: nil,
                metrics: [MetricLine(label: "Sign-in", value: expiry.localizedDescription)],
                accountInfo: accountInfoLines(for: record),
                organizationUUID: record.organizationUUID,
                ownerAccountID: account.id,
                isError: true,
                switchTarget: switchTarget(for: record),
                switchCommand: account.claudeSwapCommand,
                emoji: record.label?.emoji,
                colorHex: record.label?.color,
                isSignInExpired: true
            )
        } catch {
            DiagnosticLogger.shared.record(.error, component: "usage", code: "claude_account_failed", detail: diagnosticErrorDetail(error))
            return AccountSnapshot(
                id: record.id,
                name: record.displayName,
                provider: .claudeCode,
                primary: "Unavailable",
                subtitle: record.email ?? describe(error),
                remainingRatio: nil,
                metrics: [MetricLine(label: "Error", value: describe(error))],
                accountInfo: accountInfoLines(for: record),
                organizationUUID: record.organizationUUID,
                ownerAccountID: account.id,
                isError: true,
                switchTarget: switchTarget(for: record),
                switchCommand: account.claudeSwapCommand,
                emoji: record.label?.emoji,
                colorHex: record.label?.color
            )
        }
    }

    private func describe(_ error: Error) -> String {
        guard let http = error as? HTTPStatusError, http.statusCode == 401 else {
            return error.localizedDescription
        }
        return "Anthropic rejected this sign-in. Open Claude Code or try /status in an existing session, then refresh Toki. Use /login only if Claude Code cannot restore access."
    }

    enum Disposition: Equatable {
        case useToken(String)
        case expired(ClaudeSignInExpiredError)
    }

    static func disposition(for record: ClaudeCodeAccountRecord, now: Date = Date()) throws -> Disposition {
        if let loadError = record.loadError {
            throw LocalizedErrorMessage(loadError)
        }
        guard let credentials = record.credentials, !credentials.isEmpty else {
            throw LocalizedErrorMessage("No credentials found")
        }
        let token = try ClaudeCodeCredentialReader.extractToken(from: credentials)
        guard !token.isExpired(asOf: now) else {
            return .expired(ClaudeSignInExpiredError(accountLabel: record.email, isActiveAccount: record.isActive))
        }
        return .useToken(token.accessToken)
    }

    private func snapshot(for record: ClaudeCodeAccountRecord) async throws -> AccountSnapshot {
        let (json, current) = try await Self.usageJSON(for: record, reread: reread, profile: { token in
            try await requestJSON(url: Self.profileURL, headers: Self.oauthHeaders(accessToken: token), timeout: 10)
        }) { token in
            try await requestJSON(url: Self.usageURL, headers: Self.oauthHeaders(accessToken: token))
        }
        let usage = ClaudeCodeUsage(json: json)
        guard usage.hasUsage else {
            throw LocalizedErrorMessage("Claude Code usage unavailable")
        }

        let primaryMetric = usage.primaryMetric ?? UsageMetric(label: "Daily", utilization: usage.worstUtilization ?? 0, resetDescription: nil)
        let usedRatio = max(0, min(1, primaryMetric.utilization / 100))
        let remainingRatio = max(0, min(1, 1 - usedRatio))
        let percentLeft = Int((remainingRatio * 100).rounded())
        let primary = "\(percentLeft)% left"
        let email = record.email ?? current.credentials.flatMap(ClaudeCodeCredentialReader.emailIdentifier)
        // A Keychain-to-file fallback changes the source but not the account. Keep the reset
        // credits when the registry already pinned both email and organization; a source
        // change with no identity to compare is still treated as a different account.
        let creditsBelongToRecord = current.source == record.source
            || (record.email != nil && record.organizationUUID != nil)
        // Discovery resolves labels before the profile can fill a missing organization UUID.
        // Re-resolve with the verified identity so a UUID-scoped nickname is not lost.
        let resolvedLabel = ClaudeCodeAccountDiscovery.resolveLabel(
            email: email,
            organizationName: record.organizationName,
            organizationUUID: current.organizationUUID,
            labels: labels
        ) ?? record.label
        var displayRecord = record
        displayRecord.label = resolvedLabel

        return AccountSnapshot(
            id: record.id,
            name: displayRecord.displayName,
            provider: .claudeCode,
            primary: primary,
            subtitle: email ?? "Claude Code OAuth usage",
            remainingRatio: remainingRatio,
            progressRatio: usedRatio,
            resetCreditsAvailable: creditsBelongToRecord ? usage.resetCreditsAvailable : 0,
            resetCreditExpiry: creditsBelongToRecord ? usage.resetCreditExpiry : nil,
            resetCreditGroups: creditsBelongToRecord ? usage.resetCreditGroups : [],
            resetCreditGrants: creditsBelongToRecord ? usage.resetCreditGrants : [],
            metrics: usage.metrics,
            accountInfo: accountInfoLines(for: record, credentials: current.credentials),
            organizationUUID: current.organizationUUID
                ?? record.organizationUUID
                ?? current.credentials.flatMap(ClaudeCodeCredentialReader.organizationUUID),
            ownerAccountID: account.id,
            switchTarget: switchTarget(for: record),
            switchCommand: account.claudeSwapCommand,
            emoji: resolvedLabel?.emoji,
            colorHex: resolvedLabel?.color,
            primaryWindow: usage.rateLimitWindows.first,
            secondaryWindow: usage.rateLimitWindows.dropFirst().first,
            modelWindows: usage.modelWindows
        )
    }

    static func usageJSON(
        for record: ClaudeCodeAccountRecord,
        reread: (ClaudeCodeAccountRecord) throws -> ClaudeCodeAccountRecord,
        profile: (String) async throws -> Any,
        request: (String) async throws -> Any
    ) async throws -> (Any, ClaudeCodeAccountRecord) {
        var current = record
        var accessToken: String
        var rereadAttempted = false
        switch try Self.disposition(for: record) {
        case .expired(let expiry):
            rereadAttempted = true
            do {
                let refreshed = try reread(record)
                guard case .useToken(let usable) = try Self.disposition(for: refreshed) else { throw expiry }
                current = try await verifiedRecord(refreshed, expected: record, profile: profile(usable))
                accessToken = usable
            } catch {
                if !(error is ClaudeSignInExpiredError) {
                    DiagnosticLogger.shared.record(.warning, component: "usage", code: "claude_recovery_failed", detail: diagnosticErrorDetail(error))
                }
                throw expiry
            }
        case .useToken(let token):
            accessToken = token
            // A claude-swap record's token comes from the registry, not from the live
            // sign-in. Verify the profile still names the email/org the registry recorded
            // before trusting the usage or reset credits it returns.
            if record.isSwapRecord {
                current = try await verifiedRecord(record, expected: record, profile: profile(token))
            }
        }
        let json: Any
        do {
            json = try await request(accessToken)
        } catch let unauthorized as HTTPStatusError where unauthorized.statusCode == 401 {
            guard !rereadAttempted else { throw unauthorized }
            do {
                let refreshed = try reread(current)
                guard case .useToken(let usable) = try Self.disposition(for: refreshed), usable != accessToken else { throw unauthorized }
                current = try await verifiedRecord(refreshed, expected: current, profile: profile(usable))
                accessToken = usable
            } catch {
                DiagnosticLogger.shared.record(.warning, component: "usage", code: "claude_recovery_failed", detail: diagnosticErrorDetail(error))
                throw unauthorized
            }
            json = try await request(accessToken)
        }
        // A token-only sign-in has no identity to bind a reset to. Resolve the profile only
        // when the usage actually offers a reset credit, so ordinary refreshes stay one call.
        if (current.email == nil || current.organizationUUID == nil),
           ClaudeCodeUsage(json: json).resetCreditsAvailable > 0 {
            current = try await verifiedRecord(current, expected: current, profile: profile(accessToken))
        }
        return (json, current)
    }

    private func reread(_ record: ClaudeCodeAccountRecord) throws -> ClaudeCodeAccountRecord {
        let source = record.source.hasSuffix(" active") ? String(record.source.dropLast(" active".count)) : record.source
        var bundle: ClaudeCodeCredentialReader.CredentialBundle
        if source == "Config" || source == "Command" || source.hasPrefix("Env ") {
            bundle = try ClaudeCodeCredentialReader.readCredentials(
                account: account,
                allowsKeychain: allowsKeychain,
                allowsKeyCommands: allowsKeyCommands
            )
        } else {
            bundle = try ClaudeCodeCredentialReader.reread(
                source: source,
                email: record.email,
                allowsKeychain: allowsKeychain
            )
        }
        if source.hasPrefix("Keychain "),
           record.email != nil, record.organizationUUID != nil,
           try ClaudeCodeCredentialReader.extractToken(from: bundle.credentials).isExpired(),
           let file = try? ClaudeCodeCredentialReader.readCredentialsFile(),
           let token = try? ClaudeCodeCredentialReader.extractToken(from: file.credentials), !token.isExpired() {
            bundle = file
        }
        var updated = record
        updated.credentials = bundle.credentials
        updated.source = bundle.source == source ? record.source : bundle.source
        return updated
    }

    private static func verifiedRecord(_ candidate: ClaudeCodeAccountRecord, expected: ClaudeCodeAccountRecord, profile: Any) throws -> ClaudeCodeAccountRecord {
        guard let profile = profile as? [String: Any],
              let account = profile["account"] as? [String: Any],
              let email = account["email"] as? String, email.contains("@"),
              let organization = profile["organization"] as? [String: Any],
              let organizationUUID = organization["uuid"] as? String, !organizationUUID.isEmpty,
              expected.email == nil || expected.email?.caseInsensitiveCompare(email) == .orderedSame,
              expected.organizationUUID == nil || expected.organizationUUID == organizationUUID,
              candidate.source == expected.source || (expected.email != nil && expected.organizationUUID != nil) else {
            throw LocalizedErrorMessage("Claude Code credential source has a different or unknown account identity")
        }
        var verified = candidate
        if verified.email == nil { verified.email = email }
        if verified.organizationUUID == nil { verified.organizationUUID = organizationUUID }
        return verified
    }

    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!
    private static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!

    static func oauthHeaders(accessToken: String) -> [String: String] {
        [
            "Authorization": "Bearer \(accessToken)",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": claudeCodeSurfaceUserAgent
        ]
    }

    private static func resetGrantRequest(
        account: AccountConfig,
        recordID: String?,
        creditID: String?,
        condition: AutoRedeemCondition?,
        allowsKeychain: Bool,
        expectedEmail: String?,
        expectedOrganizationUUID: String?
    ) async throws -> (organizationUUID: String, headers: [String: String], grantID: String, creditExpiry: Date?) {
        let records = ClaudeCodeAccountDiscovery.discover(
            config: account,
            labels: [],
            allowsKeychain: allowsKeychain
        )
        let record: ClaudeCodeAccountRecord
        if let recordID {
            guard let named = records.first(where: { $0.id == recordID }) else {
                throw LocalizedErrorMessage("That Claude account is no longer signed in, so no reset was redeemed.")
            }
            record = named
        } else {
            guard let fallback = records.first(where: { $0.isActive }) ?? records.first else {
                throw LocalizedErrorMessage("No Claude account found")
            }
            record = fallback
        }
        var current = record
        let accessToken: String
        switch try disposition(for: record) {
        case .expired:
            // The Keychain entry can expire while the file-backed copy is still usable.
            // Re-read before refusing the reset, the same way a usage refresh does.
            current = try ClaudeCodeUsageClient(
                account: account,
                labels: [],
                allowsKeychain: allowsKeychain
            ).reread(record)
            guard case .useToken(let token) = try disposition(for: current) else {
                throw ClaudeSignInExpiredError(accountLabel: record.email, isActiveAccount: record.isActive)
            }
            accessToken = token
        case .useToken(let token):
            accessToken = token
        }
        // A reread can land on a different login (for example the file copy after the
        // Keychain entry expired). Verify the token's profile against the selected account
        // before the organization in it can be used to redeem a reset.
        let profile = try await requestJSON(url: profileURL, headers: oauthHeaders(accessToken: accessToken))
        current = try verifiedRecord(current, expected: record, profile: profile)
        // The row the user confirmed must still be the login behind this token. Discovery can
        // rebuild a fallback row from whatever is signed in now, so compare against the
        // identity captured when the snapshot was shown.
        guard expectedEmail != nil || expectedOrganizationUUID != nil else {
            throw LocalizedErrorMessage("This account has no verified identity yet. Refresh Toki before redeeming a reset.")
        }
        if let expectedEmail,
           current.email?.caseInsensitiveCompare(expectedEmail) != .orderedSame {
            throw LocalizedErrorMessage("The Claude sign-in changed since this account was shown, so no reset was redeemed.")
        }
        if let expectedOrganizationUUID,
           current.organizationUUID != expectedOrganizationUUID {
            throw LocalizedErrorMessage("The Claude organization changed since this account was shown, so no reset was redeemed.")
        }
        // The verified profile's organization is the authority for the reset endpoint.
        guard let organizationUUID = current.organizationUUID
            ?? current.credentials.flatMap(ClaudeCodeCredentialReader.organizationUUID) else {
            throw LocalizedErrorMessage("No Claude organization found for this account")
        }

        let headers = oauthHeaders(accessToken: accessToken)
        let liveUsage = ClaudeCodeUsage(json: try await requestJSON(url: usageURL, headers: headers))
        let grant = try validatedResetGrant(in: liveUsage, creditID: creditID, condition: condition)
        return (organizationUUID, headers, grant.grantID, grant.expiry)
    }

    static func validatedResetGrant(
        in usage: ClaudeCodeUsage,
        creditID: String?,
        condition: AutoRedeemCondition?,
        now: Date = Date()
    ) throws -> (grantID: String, expiry: Date?) {
        guard let grantID = usage.resetGrantID,
              creditID == nil || creditID == grantID else {
            throw LocalizedErrorMessage("The selected reset is no longer available to redeem.")
        }
        if let condition {
            if case .weeklyAtOrBelow = condition {
                let activeGroup = usage.resetCreditGroups.first(where: { $0.grantID == grantID })
                guard let activeGroup,
                      activeGroup.kind == .standard,
                      activeGroup.clears.contains(where: { $0.lowercased() == "seven_day" }) else {
                    throw LocalizedErrorMessage("The active reset credit does not clear the 7-day rate limit window.")
                }
            }
            guard autoRedeemConditionHolds(
                condition,
                weeklyWindow: weeklyQuotaWindow(among: usage.rateLimitWindows),
                soonestExpiry: usage.resetCreditExpiry,
                now: now
            ) else {
                throw LocalizedErrorMessage("The auto-redeem trigger no longer holds on live data, so no reset was redeemed.")
            }
        }
        return (grantID, usage.resetCreditExpiry)
    }

    // Only classify failures before dispatch. A timeout or HTTP error from the
    // redemption POST cannot tell us whether the grant was spent.
    static func preflightFailure(_ error: Error) -> ResetNotAttempted {
        if let http = error as? HTTPStatusError, http.statusCode == 429 {
            return ResetNotAttempted(
                reason: "Claude rate-limited the reset check. No reset was sent. Wait before checking again.",
                underlyingError: error,
                preflightFailure: .rateLimited,
                retryAfterSeconds: http.retryAfterSeconds.flatMap { $0 >= 0 ? $0 : nil }
            )
        }
        if error is ClaudeSignInExpiredError || (error as? HTTPStatusError)?.statusCode == 401 {
            return ResetNotAttempted(
                reason: "Claude sign-in needs attention. Open Claude Code or try /status, then refresh Toki. No reset was sent.",
                underlyingError: error,
                preflightFailure: .signInRequired
            )
        }
        return ResetNotAttempted(reason: error.localizedDescription, underlyingError: error, preflightFailure: .validationFailed)
    }

    static func consumeRateLimitResetCredit(
        account: AccountConfig,
        recordID: String? = nil,
        creditID: String? = nil,
        condition: AutoRedeemCondition?,
        allowsKeychain: Bool = true,
        expectedEmail: String? = nil,
        expectedOrganizationUUID: String? = nil
    ) async throws -> RedeemedReset {
        let organizationUUID: String
        let headers: [String: String]
        let grantID: String
        let creditExpiry: Date?
        do {
            (organizationUUID, headers, grantID, creditExpiry) = try await resetGrantRequest(
                account: account,
                recordID: recordID,
                creditID: creditID,
                condition: condition,
                allowsKeychain: allowsKeychain,
                expectedEmail: expectedEmail,
                expectedOrganizationUUID: expectedOrganizationUUID
            )
        } catch {
            throw preflightFailure(error)
        }

        guard let url = URL(string: "https://api.anthropic.com/api/organizations/\(organizationUUID)/reset_rate_limits") else {
            throw ResetNotAttempted(reason: "Invalid Claude reset endpoint URL.", preflightFailure: .validationFailed)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "program": "cedar_ember",
            "grant_id": grantID,
            "request_id": UUID().uuidString
        ])

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            recordAPIFailure(url, method: "POST", error: error)
            throw error
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let body = String(data: data.prefix(200), encoding: .utf8) ?? ""
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            recordAPIFailure(url, method: "POST", error: HTTPStatusError(statusCode: status, body: body))
            throw LocalizedErrorMessage("Failed to redeem reset. \(body)")
        }
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let result = payload?["result"] as? String, !result.isEmpty else {
            throw LocalizedErrorMessage("Claude did not confirm the reset. It may still have been redeemed, so Toki is reading your usage again.")
        }
        return RedeemedReset(outcome: result, creditExpiry: creditExpiry)
    }

    private func switchTarget(for record: ClaudeCodeAccountRecord) -> String? {
        guard !record.isActive else { return nil }
        if let accountNumber = record.accountNumber {
            return "\(accountNumber)"
        }
        return record.email
    }

    private func accountInfoLines(for record: ClaudeCodeAccountRecord, credentials: String? = nil) -> [MetricLine] {
        var lines: [MetricLine] = []
        if let email = record.email ?? credentials.flatMap(ClaudeCodeCredentialReader.emailIdentifier) {
            lines.append(MetricLine(label: "Email", value: email))
        }
        if let organizationName = record.organizationName {
            lines.append(MetricLine(label: "Org", value: organizationName))
        } else if let credentials,
                  let org = ClaudeCodeCredentialReader.organizationName(from: credentials) {
            lines.append(MetricLine(label: "Org", value: org))
        }
        if let organizationUUID = record.organizationUUID {
            lines.append(MetricLine(label: "Org ID", value: compactIdentifier(organizationUUID)))
        }
        return lines
    }
}
