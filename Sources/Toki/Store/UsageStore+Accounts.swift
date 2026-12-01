import Foundation

extension UsageStore {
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
            manualResetPending.insert(accountID)
        }
        let expectedIdentity = snapshot.codexIdentity
        let allowsKeychain = allowsKeychainReads
        let expectedEmail = emailAddress(in: snapshot)
        let expectedOrganizationUUID = snapshot.organizationUUID
        Task {
            defer {
                resettingAccountIDs.remove(accountID)
                if condition == nil {
                    if manualResetCompletedAt[accountID] == nil {
                        manualResetCompletedAt[accountID] = Date()
                    }
                    // A refresh that was queued while the reset ran must start now, not
                    // immediately in the refresh defer (which would observe the reset mid-flight).
                    refreshOnceIdle()
                }
            }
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
            if redeemSpentNothing(result) {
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

    func autoRedeemResets(in snapshots: [AccountSnapshot], at date: Date) {
        scheduleExpiringResetCheck(for: snapshots, after: date)
        guard preferences.autoResetEnabled else {
            return
        }
        for snapshot in snapshots {
            guard !resettingAccountIDs.contains(snapshot.id),
                  !manualResetPending.contains(snapshot.id),
                  let claim = autoRedeemClaim(
                      for: snapshot,
                      preferences: preferences,
                      lastRedeemedWindowEnd: usageState.autoRedeemedWindowEnds[snapshot.id],
                      lastRedeemedExpiry: usageState.autoRedeemedExpiries[snapshot.id],
                      lastRedeemedGrantID: usageState.autoRedeemedGrantIDs[snapshot.id],
                      blockedTriggers: blockedAutoRedeemTriggers(accountID: snapshot.id, at: date),
                      now: date
                  ) else {
                continue
            }
            let started = startResetRedeem(snapshot: snapshot, creditID: claim.creditID, condition: claim.condition) { [weak self] result in
                self?.finishAutoRedeem(claim, for: snapshot, result: result)
            }
            if started {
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
        case .failure(let error) where error is ResetNotAttempted:
            releaseAutoRedeem(claim, for: snapshot)
        case .failure:
            break
        }
    }

    private func releaseAutoRedeem(_ claim: AutoRedeemClaim, for snapshot: AccountSnapshot) {
        let now = Date()
        releaseAutoRedeemGuard(for: claim, accountID: snapshot.id)
        let retries = autoRedeemRetries(
            afterReleasing: claim,
            expiryRuleMatches: matchingExpiryClaim(afterReleasing: claim, for: snapshot, now: now) != nil,
            now: now
        )
        for (trigger, retryAt) in retries {
            autoRedeemRetryTimes[autoRedeemRetryKey(for: trigger, accountID: snapshot.id)] = retryAt
        }
        scheduleExpiringResetCheck(for: snapshots, after: now)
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
                  now: now
              ),
              expiryClaim.trigger == .expiry else {
            return nil
        }
        return expiryClaim
    }

    private func autoRedeemRetryKey(for trigger: AutoRedeemClaim.Trigger, accountID: String) -> String {
        "\(trigger.rawValue):\(accountID)"
    }

    private func blockedAutoRedeemTriggers(accountID: String, at date: Date) -> Set<AutoRedeemClaim.Trigger> {
        Set(AutoRedeemClaim.Trigger.allCases.filter {
            (autoRedeemRetryTimes[autoRedeemRetryKey(for: $0, accountID: accountID)] ?? .distantPast) > date
        })
    }

    private func releaseAutoRedeemGuard(for claim: AutoRedeemClaim, accountID: String) {
        if let current = autoRedeemGuard(for: claim.trigger, accountID: accountID),
           abs(current.timeIntervalSince(claim.guardDate)) < 1 {
            setAutoRedeemGuard(nil, for: claim.trigger, accountID: accountID)
        }
    }

    private func autoRedeemGuard(for trigger: AutoRedeemClaim.Trigger, accountID: String) -> Date? {
        switch trigger {
        case .weekly: return usageState.autoRedeemedWindowEnds[accountID]
        case .expiry: return usageState.autoRedeemedExpiries[accountID]
        }
    }

    private func setAutoRedeemGuard(_ date: Date?, for trigger: AutoRedeemClaim.Trigger, accountID: String, grantID: String? = nil) {
        switch trigger {
        case .weekly:
            usageState.autoRedeemedWindowEnds[accountID] = date
        case .expiry:
            usageState.autoRedeemedExpiries[accountID] = date
            if date != nil {
                if let grantID {
                    usageState.autoRedeemedGrantIDs[accountID] = grantID
                }
            } else {
                usageState.autoRedeemedGrantIDs.removeValue(forKey: accountID)
            }
        }
        StateLoader.save(usageState)
    }

    // Refreshes run every few minutes, which can land after a short expiry window has passed.
    private func scheduleExpiringResetCheck(for snapshots: [AccountSnapshot], after date: Date) {
        expiringResetTimer?.invalidate()
        expiringResetTimer = nil
        guard preferences.autoResetEnabled, let minutes = preferences.autoResetMinutesBeforeExpiry else {
            return
        }
        let eligible = snapshots.filter {
            canAutoRedeemReset($0.provider)
                && !$0.isError
                && $0.resetCreditsAvailable > 0
                && canRedeemCodexReset($0)
        }
        let expiryChecks = eligible.flatMap { snapshot -> [Date] in
            if snapshot.provider == .codex && !snapshot.resetCreditGrants.isEmpty {
                return snapshot.resetCreditGrants.compactMap { grant in
                    guard let expiry = grant.expiry else { return nil }
                    return expiry.addingTimeInterval(-TimeInterval(minutes * 60))
                }
            }
            if !snapshot.resetCreditGroups.isEmpty {
                return snapshot.resetCreditGroups.compactMap { group in
                    guard group.canRedeemNow, let expiry = group.expiry else { return nil }
                    return expiry.addingTimeInterval(-TimeInterval(minutes * 60))
                }
            }
            guard let expiry = snapshot.resetCreditExpiry else { return [] }
            return [expiry.addingTimeInterval(-TimeInterval(minutes * 60))]
        }
        let retryChecks = eligible.compactMap { autoRedeemRetryTimes[autoRedeemRetryKey(for: .expiry, accountID: $0.id)] }
        let nextCheck = (expiryChecks + retryChecks).filter { $0 > date }.min()
        guard let nextCheck else {
            return
        }
        expiringResetTimer = Timer.scheduledTimer(withTimeInterval: nextCheck.timeIntervalSince(date), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.autoRedeemResets(in: self.snapshots, at: Date())
            }
        }
    }

    private func resetCapableAccount(for snapshot: AccountSnapshot) -> AccountConfig? {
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
