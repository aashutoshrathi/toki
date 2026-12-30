import Foundation

struct AutoRedeemRetryKey: Hashable {
    let accountID: String
    var expiryCredit: ExpiringResetKey? = nil
}

struct ResetRedeemPlan: Sendable {
    let accountID: String
    let accountName: String
    let provider: Provider
    let grantID: String?
    let grantTitle: String
    let clears: [String]
    let expiry: Date?
    let eligible: Bool
    let reason: String?
}

struct ResetRedeemOutcome: Sendable {
    let accountID: String
    let accountName: String
    let provider: Provider
    let grantID: String?
    let outcome: String
    let spent: Bool
    let detail: String
    let verifiedAt: Date
}

extension CLICommandFailure {
    static func resetRedemption(_ error: Error) -> CLICommandFailure {
        var details: [String: JSONValue]?
        if let failure = error as? ResetNotAttempted, let cause = failure.preflightFailure {
            details = ["reset_request_sent": .bool(false), "preflight_reason": .string(cause.rawValue)]
            if let delay = failure.retryAfterSeconds {
                details?["retry_after_seconds"] = .int(delay)
            }
        }
        return CLICommandFailure(
            command: "resets redeem",
            source: "app",
            code: "provider_unavailable",
            message: error.localizedDescription,
            exitCode: .operationFailed,
            details: details
        )
    }
}

extension UsageStore {
    /// Hides or restores account cards in the Accounts list. Display only: tracking,
    /// menu-bar pins and notifications are untouched, so a pinned provider stays in the
    /// menu bar even while its card is folded away - unpinning is Settings' job, and
    /// silently changing it from a card button would be the surprising behaviour.
    func setAccountsHidden(_ ids: [String], hidden: Bool) {
        var next = preferences
        next.setAccountsHidden(ids, hidden: hidden)
        guard next != preferences else { return }
        updatePreferences(next)
    }

    func planResetRedeem(accountID: String, creditID: String?, selectNext: Bool) -> Result<ResetRedeemPlan, CLICommandFailure> {
        guard let snapshot = snapshots.first(where: { $0.id == accountID }) else {
            return .failure(CLICommandFailure(
                command: "resets redeem",
                source: "app",
                code: "account_not_found",
                message: "No account found with id `\(accountID)`.",
                exitCode: .notFound
            ))
        }
        guard snapshot.provider == .codex || snapshot.provider == .claudeCode else {
            return .failure(CLICommandFailure(
                command: "resets redeem",
                source: "app",
                code: "unsupported_provider_capability",
                message: "Provider `\(CLIProviderSlug.slug(for: snapshot.provider))` does not support reset credits.",
                exitCode: .notFound
            ))
        }
        let grants = snapshot.allResetGrants
        guard !grants.isEmpty else {
            return .failure(CLICommandFailure(
                command: "resets redeem",
                source: "app",
                code: "grant_ineligible",
                message: "Account `\(accountID)` has no available reset credits.",
                exitCode: .preconditionFailed
            ))
        }
        let chosen: ResetGrantItem
        if let creditID {
            guard let exact = grants.first(where: { $0.id == creditID || $0.redemptionID == creditID }) else {
                return .failure(CLICommandFailure(
                    command: "resets redeem",
                    source: "app",
                    code: "grant_not_found",
                    message: "No reset grant `\(creditID)` found on account `\(accountID)`.",
                    exitCode: .notFound
                ))
            }
            chosen = exact
        } else if selectNext {
            guard let next = grants.first(where: { $0.isNext }) ?? grants.first else {
                return .failure(CLICommandFailure(
                    command: "resets redeem",
                    source: "app",
                    code: "grant_ineligible",
                    message: "No active reset grant available on account `\(accountID)`.",
                    exitCode: .preconditionFailed
                ))
            }
            chosen = next
        } else {
            return .failure(CLICommandFailure(
                command: "resets redeem",
                source: "app",
                code: "invalid_arguments",
                message: "Specify either `--grant <id>` or `--next`.",
                exitCode: .invalidArguments
            ))
        }

        let eligible = canRedeemCodexReset(snapshot) && chosen.isNext && !(chosen.requiresLimit && !chosen.atLimit) && !resettingAccountIDs.contains(snapshot.id)
        let reason: String?
        if resettingAccountIDs.contains(snapshot.id) {
            reason = "A reset is already in progress for this account."
        } else if !chosen.isNext {
            reason = "Grant is queued behind the active reset."
        } else if chosen.requiresLimit && !chosen.atLimit {
            reason = "Grant requires reaching the rate limit first."
        } else if !canRedeemCodexReset(snapshot) {
            reason = "Account is currently ineligible to redeem a reset."
        } else {
            reason = nil
        }

        return .success(ResetRedeemPlan(
            accountID: snapshot.id,
            accountName: snapshot.name,
            provider: snapshot.provider,
            grantID: chosen.redemptionID ?? chosen.id,
            grantTitle: chosen.title,
            clears: chosen.clears,
            expiry: chosen.expiry,
            eligible: eligible,
            reason: reason
        ))
    }

    func redeemResetCreditAsync(accountID: String, creditID: String?, selectNext: Bool) async -> Result<ResetRedeemOutcome, CLICommandFailure> {
        let planResult = planResetRedeem(accountID: accountID, creditID: creditID, selectNext: selectNext)
        let plan: ResetRedeemPlan
        switch planResult {
        case .failure(let failure): return .failure(failure)
        case .success(let value): plan = value
        }
        guard plan.eligible else {
            return .failure(CLICommandFailure(
                command: "resets redeem",
                source: "app",
                code: resettingAccountIDs.contains(accountID) ? "busy" : "grant_ineligible",
                message: plan.reason ?? "Reset grant cannot be redeemed right now.",
                exitCode: .preconditionFailed
            ))
        }
        guard let snapshot = snapshots.first(where: { $0.id == accountID }) else {
            return .failure(CLICommandFailure(
                command: "resets redeem",
                source: "app",
                code: "stale_target",
                message: "Account `\(accountID)` is no longer present.",
                exitCode: .preconditionFailed
            ))
        }
        let targetCreditID: String? = creditID != nil ? plan.grantID : nil
        return await withCheckedContinuation { continuation in
            let started = startResetRedeem(snapshot: snapshot, creditID: targetCreditID, condition: nil) { result in
                let now = Date()
                switch result {
                case .success(let redeemed):
                    let spent = !resetOutcomeSpentNothing(redeemed.outcome)
                    let isClaude = snapshot.provider == .claudeCode
                    let detail = isClaude
                        ? self.claudeResetOutcomeDescription(redeemed.outcome)
                        : self.resetOutcomeDescription(redeemed.outcome)
                    continuation.resume(returning: .success(ResetRedeemOutcome(
                        accountID: snapshot.id,
                        accountName: snapshot.name,
                        provider: snapshot.provider,
                        grantID: redeemed.creditID ?? plan.grantID,
                        outcome: redeemed.outcome,
                        spent: spent,
                        detail: detail,
                        verifiedAt: now
                    )))
                case .failure(let error):
                    continuation.resume(returning: .failure(.resetRedemption(error)))
                }
            }
            if !started {
                continuation.resume(returning: .failure(CLICommandFailure(
                    command: "resets redeem",
                    source: "app",
                    code: "busy",
                    message: "Reset redemption could not be started right now.",
                    exitCode: .preconditionFailed
                )))
            }
        }
    }

    func adjustUsage(accountID: String, delta: Double) {
        guard let account = config?.accounts.first(where: { $0.id == accountID }), account.provider.isConsumerTracked else {
            return
        }
        let current = usageState.accounts[accountID]?.used ?? account.used ?? usageFromRemaining(account)
        let next = max(current + delta, 0)
        usageState.accounts[accountID] = AccountUsageState(
            used: next,
            lastResetAt: usageState.accounts[accountID]?.lastResetAt ?? resetAnchorDate(for: account)
        )
        StateLoader.save(usageState)
        refresh()
    }

    func resetUsage(accountID: String) {
        guard let account = config?.accounts.first(where: { $0.id == accountID }), account.provider.isConsumerTracked else {
            return
        }
        usageState.accounts[accountID] = AccountUsageState(used: 0, lastResetAt: Date())
        StateLoader.save(usageState)
        refresh()
    }

    func consumeResetCredit(accountID: String, creditID: String? = nil) {
        guard let snapshot = snapshots.first(where: { $0.id == accountID }) else { return }
        startResetRedeem(snapshot: snapshot, creditID: creditID, condition: nil, completion: nil)
    }

    /// The confirmation sheet already holds the row the user saw. Use it directly so a
    /// refresh between opening the sheet and confirming cannot swap in another login.
    func consumeResetCredit(snapshot: AccountSnapshot, creditID: String? = nil) {
        startResetRedeem(snapshot: snapshot, creditID: creditID, condition: nil, completion: nil)
    }

    @discardableResult
    private func startResetRedeem(
        snapshot: AccountSnapshot,
        creditID: String? = nil,
        condition: AutoRedeemCondition? = nil,
        completion: ((Result<RedeemedReset, Error>) -> Void)? = nil
    ) -> Bool {
        guard !resettingAccountIDs.contains(snapshot.id),
              let account = resetCapableAccount(for: snapshot),
              canRedeemCodexReset(snapshot) else {
            return false
        }
        resettingAccountIDs.insert(snapshot.id)
        let accountID = snapshot.id
        if condition == nil {
            // A manual reset must not be followed by auto-redeem on a snapshot fetched before
            // the reset. Keep the account blocked until a refresh that started afterwards lands.
            manualResetAt[accountID] = Date()
            manualResetCompletedAt.removeValue(forKey: accountID)
            throttledManualResets.remove(accountID)
            manualResetPending.insert(accountID)
        }
        let expectedIdentity = snapshot.codexIdentity
        let allowsKeychain = allowsKeychainReads
        let expectedEmail = emailAddress(in: snapshot)
        let expectedOrganizationUUID = snapshot.organizationUUID
        Task {
            let result = await Task.detached { () -> Result<RedeemedReset, Error> in
                do {
                    if account.provider == .claudeCode {
                        return .success(try await ClaudeCodeUsageClient.consumeRateLimitResetCredit(
                            account: account,
                            recordID: accountID,
                            creditID: creditID,
                            condition: condition,
                            allowsKeychain: allowsKeychain,
                            expectedEmail: expectedEmail,
                            expectedOrganizationUUID: expectedOrganizationUUID
                        ))
                    }
                    return .success(try await CodexAppServerClient.consumeRateLimitResetCredit(
                        account: account,
                        expectedIdentity: expectedIdentity,
                        creditID: creditID,
                        condition: condition
                    ))
                } catch {
                    return .failure(error)
                }
            }.value
            let spentNothing = redeemSpentNothing(result)
            defer {
                resettingAccountIDs.remove(accountID)
                expiringRedeems.removeValue(forKey: accountID)
                // A successful or uncertain POST requires a confirming refresh before
                // another credit can be selected from this account.
                if spentNothing, case .expiringBy = condition {
                    autoRedeemResets(in: snapshots.filter { $0.id == accountID }, at: Date())
                } else {
                    scheduleExpiringResetCheck(at: Date())
                }
                if condition == nil {
                    finishManualReset(accountID: accountID, result: result)
                }
            }

            let isClaude = account.provider == .claudeCode
            let title = isClaude ? "Claude reset" : "Codex reset"
            switch result {
            case .success(let redeemed):
                let outcome = redeemed.outcome
                let detail = isClaude ? claudeResetOutcomeDescription(outcome) : resetOutcomeDescription(outcome)
                appendEvent(kind: .reset, title: title, detail: detail, deliveredNotification: false)
                if !isClaude {
                    applyCodexResetOutcome(redeemed, accountID: accountID)
                }
            case .failure(let error):
                DiagnosticLogger.shared.record(.error, component: "reset", code: "consume_failed", detail: diagnosticErrorDetail(error))
                appendEvent(kind: .reset, title: "\(title) failed", detail: error.localizedDescription, deliveredNotification: false)
            }
            // Nothing was spent, so a forced re-read would only replay a rate-limited snapshot and retry at once.
            if spentNothing {
                completion?(result)
                return
            }
            // Record completion before the confirming fetch starts, or that fetch looks
            // like it began before the reset finished and gets discarded.
            if condition == nil {
                manualResetCompletedAt[accountID] = Date()
            }
            if isClaude {
                refreshClaudeAfterReset()
            } else {
                refreshCodexAfterReset(accountID: accountID)
            }
            completion?(result)
        }
        return true
    }

    func finishManualReset(accountID: String, result: Result<RedeemedReset, Error>) {
        if manualResetCompletedAt[accountID] == nil {
            manualResetCompletedAt[accountID] = Date()
        }
        // A 429 on the preflight GET must not force another GET in the same second.
        // Keep the manual guard until a normal refresh brings back a fresh reading.
        if case .failure(let error as ResetNotAttempted) = result, error.preflightFailure == .rateLimited {
            throttledManualResets.insert(accountID)
            recordResetThrottle(error, accountID: accountID, now: Date())
            return
        }
        refreshOnceIdle()
    }

    func autoRedeemResets(in snapshots: [AccountSnapshot], at date: Date) {
        defer { scheduleExpiringResetCheck(at: date) }
        guard preferences.autoResetEnabled, isNetworkAvailable else {
            return
        }
        autoRedeemRetryTimes = autoRedeemRetryTimes.filter { $0.value > date }
        resetPreflightBackoff = resetPreflightBackoff.filter { $0.value > date }
        for snapshot in snapshots {
            guard !resettingAccountIDs.contains(snapshot.id),
                  !manualResetPending.contains(snapshot.id),
                  resetPreflightBackoff[snapshot.id] == nil,
                  let claim = autoRedeemClaim(
                      for: snapshot,
                      preferences: preferences,
                      lastRedeemedWindowEnd: usageState.autoRedeemedWindowEnds[snapshot.id],
                      lastRedeemedExpiry: usageState.autoRedeemedExpiries[snapshot.id],
                      lastRedeemedGrantID: usageState.autoRedeemedGrantIDs[snapshot.id],
                      blockedTriggers: blockedAutoRedeemTriggers(accountID: snapshot.id, at: date),
                      blockedExpiryCredits: blockedExpiryCredits(accountID: snapshot.id, at: date),
                      now: date
                  ) else {
                continue
            }
            let started = startResetRedeem(snapshot: snapshot, creditID: claim.creditID, condition: claim.condition) { [weak self] result in
                self?.finishAutoRedeem(claim, for: snapshot, result: result)
            }
            if started {
                if claim.trigger == .expiry {
                    expiringRedeems[snapshot.id] = claim.guardDate
                }
                setAutoRedeemGuard(claim.guardDate, for: claim.trigger, accountID: snapshot.id, grantID: claim.creditID)
            }
        }
    }

    private func redeemSpentNothing(_ result: Result<RedeemedReset, Error>) -> Bool {
        switch result {
        case .success(let redeemed): return resetOutcomeSpentNothing(redeemed.outcome)
        case .failure(let error): return error is ResetNotAttempted
        }
    }

    private func finishAutoRedeem(_ claim: AutoRedeemClaim, for snapshot: AccountSnapshot, result: Result<RedeemedReset, Error>) {
        switch result {
        case .success(let redeemed):
            if redeemed.outcome == "reset" {
                notifyOrRecord(
                    key: "autoReset:\(claim.trigger.rawValue):\(snapshot.id)",
                    kind: .reset,
                    title: "Redeemed a reset for \(snapshot.name)",
                    detail: claim.detail,
                    at: Date()
                )
            }
            let spentID = redeemed.creditID ?? claim.creditID
            switch autoRedeemGuardUpdate(for: claim, redeemed: redeemed) {
            case .keep:
                if claim.trigger == .expiry, let spentID {
                    setAutoRedeemGuard(claim.guardDate, for: claim.trigger, accountID: snapshot.id, grantID: spentID)
                }
            case .move(let spent):
                setAutoRedeemGuard(spent, for: claim.trigger, accountID: snapshot.id, grantID: spentID)
            case .release:
                releaseAutoRedeem(claim, for: snapshot)
            }
        case .failure(let error as ResetNotAttempted):
            if error.preflightFailure == .rateLimited {
                recordResetThrottle(error, accountID: snapshot.id, now: Date())
            }
            // Only retry quickly on connectivity failures so a cached row hitting HTTP 429
            // still gets the regular provider backoff.
            releaseAutoRedeem(claim, for: snapshot, retrySoon: isConnectivityFailure(error))
        case .failure:
            break
        }
    }

    // Claude throttles the account's preflight GET, shared by both rules and all grants.
    private func recordResetThrottle(_ error: ResetNotAttempted, accountID: String, now: Date) {
        let seconds = max(1, error.retryAfterSeconds ?? 60)
        let until = now.addingTimeInterval(TimeInterval(seconds))
        resetPreflightBackoff[accountID] = max(until, resetPreflightBackoff[accountID] ?? now)
    }

    private func releaseAutoRedeem(_ claim: AutoRedeemClaim, for snapshot: AccountSnapshot, retrySoon: Bool = false) {
        let now = Date()
        releaseAutoRedeemGuard(for: claim, accountID: snapshot.id)
        let expiryClaim = claim.trigger == .expiry ? claim : matchingExpiryClaim(afterReleasing: claim, for: snapshot, now: now)
        let retries = autoRedeemRetries(
            afterReleasing: claim,
            expiryRuleMatches: expiryClaim != nil,
            retrySoon: retrySoon,
            now: now
        )
        if let weeklyRetry = retries[.weekly] {
            autoRedeemRetryTimes[AutoRedeemRetryKey(accountID: snapshot.id)] = weeklyRetry
        }
        if let expiryClaim, let expiryRetry = retries[.expiry] {
            let key = ExpiringResetKey(expiry: expiryClaim.guardDate, grantID: expiryClaim.creditID)
            autoRedeemRetryTimes[AutoRedeemRetryKey(accountID: snapshot.id, expiryCredit: key)] = expiryRetry
        }
    }

    private func matchingExpiryClaim(afterReleasing claim: AutoRedeemClaim, for snapshot: AccountSnapshot, now: Date) -> AutoRedeemClaim? {
        guard claim.trigger == .weekly,
              let expiryClaim = autoRedeemClaim(
                  for: snapshot,
                  preferences: preferences,
                  lastRedeemedWindowEnd: usageState.autoRedeemedWindowEnds[snapshot.id],
                  lastRedeemedExpiry: usageState.autoRedeemedExpiries[snapshot.id],
                  lastRedeemedGrantID: usageState.autoRedeemedGrantIDs[snapshot.id],
                  blockedTriggers: [.weekly],
                  blockedExpiryCredits: blockedExpiryCredits(accountID: snapshot.id, at: now),
                  now: now
              ),
              expiryClaim.trigger == .expiry else {
            return nil
        }
        return expiryClaim
    }

    func blockedExpiryCredits(accountID: String, at date: Date) -> Set<ExpiringResetKey> {
        var blocked = Set<ExpiringResetKey>(autoRedeemRetryTimes.compactMap { key, retry in
            guard key.accountID == accountID, retry > date else { return nil }
            return key.expiryCredit
        })
        for (grant, expiry) in usageState.guardedResetGrants[accountID] ?? [:] where expiry > date {
            blocked.insert(.grant(grant))
        }
        return blocked
    }

    private func blockedAutoRedeemTriggers(accountID: String, at date: Date) -> Set<AutoRedeemClaim.Trigger> {
        (autoRedeemRetryTimes[AutoRedeemRetryKey(accountID: accountID)] ?? .distantPast) > date ? [.weekly] : []
    }

    private func releaseAutoRedeemGuard(for claim: AutoRedeemClaim, accountID: String) {
        if let current = autoRedeemGuard(for: claim.trigger, accountID: accountID),
           abs(current.timeIntervalSince(claim.guardDate)) < 1 {
            setAutoRedeemGuard(nil, for: claim.trigger, accountID: accountID, grantID: claim.creditID)
        }
    }

    private func autoRedeemGuard(for trigger: AutoRedeemClaim.Trigger, accountID: String) -> Date? {
        switch trigger {
        case .weekly: return usageState.autoRedeemedWindowEnds[accountID]
        case .expiry: return usageState.autoRedeemedExpiries[accountID]
        }
    }

    func setAutoRedeemGuard(_ date: Date?, for trigger: AutoRedeemClaim.Trigger, accountID: String, grantID: String?) {
        if let grantID {
            usageState.guardedResetGrants[accountID, default: [:]][grantID] = date
        }
        switch trigger {
        case .weekly:
            usageState.autoRedeemedWindowEnds[accountID] = date
        case .expiry:
            usageState.autoRedeemedExpiries[accountID] = date
            usageState.autoRedeemedGrantIDs[accountID] = date == nil ? nil : grantID
        }
        StateLoader.save(usageState)
    }

    func resetCapableAccount(for snapshot: AccountSnapshot) -> AccountConfig? {
        if let exact = config?.accounts.first(where: { $0.id == snapshot.id }),
           exact.provider == .codex || exact.provider == .claudeCode {
            return exact
        }
        guard snapshot.provider == .claudeCode else { return nil }
        return config?.accounts.first { $0.provider == .claudeCode }
    }

    private func claudeResetOutcomeDescription(_ outcome: String) -> String {
        switch outcome {
        case "reset": return "Rate limit windows were reset."
        case "already_used": return "That reset was already redeemed."
        case "not_limited": return "No rate limit window needed a reset."
        case "cooldown": return "Another reset was redeemed too recently."
        case "ineligible": return "This account can't redeem a reset right now."
        default: return "Reset outcome: \(outcome)."
        }
    }

    private func refreshClaudeAfterReset() {
        for account in config?.accounts.filter({ $0.provider == .claudeCode }) ?? [] {
            usageState.apiLastCalledAt.removeValue(forKey: "\(Provider.claudeCode.rawValue):\(account.id)")
        }
        refreshOnceIdle()
    }

    private func applyCodexResetOutcome(_ redeemed: RedeemedReset, accountID: String) {
        let outcome = redeemed.outcome
        guard outcome == "reset" || outcome == "alreadyRedeemed" || outcome == "noCredit" else {
            return
        }
        snapshots = snapshots.map { snapshot in
            guard snapshot.id == accountID else { return snapshot }
            return codexSnapshotAfterReset(
                snapshot,
                resetsQuota: outcome != "noCredit",
                consumedID: redeemed.creditID
            )
        }
        lastUpdated = Date()
        updateDerivedState(for: snapshots)
    }

    private func refreshCodexAfterReset(accountID: String) {
        // A normal refresh is allowed to reuse Codex data for five minutes. Redemption is a
        // mutation, so that cache is known-stale and must not survive the confirming read.
        usageState.apiLastCalledAt.removeValue(forKey: "codex:\(accountID)")
        refreshOnceIdle()
    }

    func refreshOnceIdle() {
        if isRefreshing {
            refreshAfterCurrent = true
            return
        }
        refresh(keepsExistingSnapshots: true, minimumRefreshInterval: 0)
    }

    private func resetOutcomeDescription(_ outcome: String) -> String {
        switch outcome {
        case "reset": return "Rate limit windows were reset."
        case "nothingToReset": return "No rate limit window needed a reset."
        case "noCredit": return "No reset credits were available."
        case "alreadyRedeemed": return "That reset was already redeemed."
        default: return "Reset outcome: \(outcome)."
        }
    }

    func renameAccount(snapshot: AccountSnapshot, alias: String) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var config else { return }

        if snapshot.provider.isClaudeAccount,
           let email = emailAddress(in: snapshot) {
            var labels = config.accountLabels ?? []
            let orgUUID = snapshot.organizationUUID
            let orgName = organizationName(in: snapshot)
            let match = claudeLabelMatchIndex(
                email: email,
                organizationName: orgName,
                organizationUUID: orgUUID,
                labels: labels
            )
            if let match {
                labels[match].nickname = trimmed
                if labels[match].organizationUuid == nil { labels[match].organizationUuid = orgUUID }
                if labels[match].organizationName == nil { labels[match].organizationName = orgName }
            } else if orgUUID != nil || orgName != nil {
                // A scoped identity with no matching label is a new workspace, so append one.
                labels.append(AccountLabelConfig(
                    email: email,
                    organizationUuid: orgUUID,
                    organizationName: orgName,
                    nickname: trimmed,
                    emoji: nil,
                    color: nil
                ))
            } else {
                // No organization to disambiguate and no unambiguous label: decline rather
                // than rename a workspace the user did not point at.
                return
            }
            config.accountLabels = labels
        } else if let index = config.accounts.firstIndex(where: { $0.id == snapshot.id }) {
            config.accounts[index].name = trimmed
        } else {
            // Auto-detected/synthetic rows have no config entry. Writing one here would turn a
            // transient discovery into a permanent account the user never connected.
            return
        }

        do {
            try ConfigLoader.save(config)
            self.config = config
            // Labels are part of what a fetch resolves, so an in-flight fetch must not write
            // snapshots named from the previous labels.
            configGeneration &+= 1
            snapshots = snapshots.map { current in
                guard current.id == snapshot.id else { return current }
                var updated = current
                updated.name = trimmed
                return updated
            }
            // recommendation/menu bar text and the status cache all embed account names -
            // without this they'd keep showing the old name until the next refresh.
            updateDerivedState(for: snapshots)
        } catch {
            DiagnosticLogger.shared.record(.error, component: "config", code: "alias_save_failed", detail: diagnosticErrorDetail(error))
            configError = "Could not save alias: \(error.localizedDescription)"
        }
    }
}

func codexSnapshotAfterReset(
    _ snapshot: AccountSnapshot,
    resetsQuota: Bool,
    consumedID: String? = nil
) -> AccountSnapshot {
    guard snapshot.provider == .codex else { return snapshot }
    var updated = snapshot
    updated.resetCreditsAvailable = max(0, snapshot.resetCreditsAvailable - 1)
    if resetsQuota,
       let consumedID,
       let consumedIndex = snapshot.resetCreditGrants.firstIndex(where: { $0.redemptionID == consumedID }) {
        updated.resetCreditGrants.remove(at: consumedIndex)
        updated.resetCreditExpiry = updated.resetCreditGrants.compactMap(\.expiry).first
    } else {
        updated.resetCreditGrants = []
        updated.resetCreditExpiry = nil
    }
    if updated.resetCreditsAvailable == 0 {
        updated.resetCreditGrants = []
        updated.resetCreditExpiry = nil
    }
    for index in updated.resetCreditGrants.indices {
        updated.resetCreditGrants[index].isNext = index == 0
    }

    let windowLabels = Set([snapshot.primaryWindow?.label, snapshot.secondaryWindow?.label].compactMap { $0 })
    updated.metrics = snapshot.metrics.compactMap { metric in
        if metric.label == "Resets" {
            if updated.resetCreditsAvailable > 0 {
                var value = "\(updated.resetCreditsAvailable) available"
                if let expiry = updated.resetCreditExpiry {
                    value += " · expires \(resetDescription(for: expiry))"
                }
                var updatedMetric = metric
                updatedMetric.value = value
                return updatedMetric
            }
            return nil
        }
        if resetsQuota, windowLabels.contains(metric.label) {
            var updatedMetric = metric
            updatedMetric.value = "0% used"
            return updatedMetric
        }
        if resetsQuota, metric.label == "Limit" {
            return nil
        }
        return metric
    }

    guard resetsQuota else { return updated }
    updated.primary = "100% left"
    updated.remainingRatio = 1
    updated.progressRatio = 0
    updated.primaryWindow = snapshot.primaryWindow.map {
        RateLimitWindow(label: $0.label, percentLeft: 100, resetHint: nil)
    }
    updated.secondaryWindow = snapshot.secondaryWindow.map {
        RateLimitWindow(label: $0.label, percentLeft: 100, resetHint: nil)
    }
    return updated
}
