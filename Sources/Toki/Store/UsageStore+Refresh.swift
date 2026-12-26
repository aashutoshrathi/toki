import Foundation

extension UsageStore {
    func refresh(
        keepsExistingSnapshots: Bool = true,
        minimumRefreshInterval: TimeInterval? = nil,
        queueIfBusy: Bool = false
    ) {
        guard isNetworkAvailable else {
            logDebug("Refresh skipped - internet connection unavailable")
            return
        }
        guard let config else { return }
        if isRefreshing {
            if queueIfBusy { refreshAfterCurrent = true }
            logDebug("Refresh skipped - already in progress")
            return
        }
        isRefreshing = true
        let minimumRefreshInterval = refreshAfterCurrent ? 0 : minimumRefreshInterval
        refreshAfterCurrent = false
        logDebug("Refresh started")
        if !keepsExistingSnapshots || snapshots.isEmpty {
            snapshots = config.accounts.map(AccountSnapshot.loading)
        }
        let currentState = usageState
        let previousSnapshots = snapshots
        let startedForConnectivityGeneration = connectivityGeneration
        let startedForConfigGeneration = configGeneration
        let startedAt = Date()

        Task {
            defer {
                isRefreshing = false
                if refreshAfterReconnect || refreshAfterCurrent, isNetworkAvailable {
                    refreshAfterReconnect = false
                    // While a manual reset is running, its completion launches the queued
                    // refresh. Starting one now would observe the reset mid-flight, discard
                    // its own result, and loop.
                    if !manualResetPending.contains(where: { manualResetCompletedAt[$0] == nil }) {
                        refresh(keepsExistingSnapshots: true, minimumRefreshInterval: 0)
                    }
                }
            }
            let response = await UsageFetcher.fetch(
                config: config,
                state: currentState,
                previousSnapshots: previousSnapshots,
                minimumRefreshInterval: minimumRefreshInterval,
                allowsKeychain: allowsKeychainReads
            )
            guard isNetworkAvailable,
                  connectivityGeneration == startedForConnectivityGeneration,
                  configGeneration == startedForConfigGeneration else {
                logDebug("Refresh result discarded - config or connectivity changed during fetch")
                return
            }
            // A reset that started while this fetch was in flight makes its snapshots stale.
            // A reset still running is also not safe to observe yet. Discard the whole result
            // rather than writing pre-reset data back over the optimistic state, and queue a
            // replacement so unrelated accounts are not left stale until the next timer tick.
            let resetInFlight = manualResetPending.contains { manualResetCompletedAt[$0] == nil }
            let resetStartedAfterFetch = manualResetPending.contains {
                (manualResetAt[$0] ?? .distantPast) > startedAt
            }
            // A fetch that began before the reset finished cannot describe the post-reset
            // account, even if it returns after completion.
            let resetCompletedAfterFetch = manualResetPending.contains {
                if let completed = manualResetCompletedAt[$0] { return startedAt < completed }
                return false
            }
            if resetInFlight || resetStartedAfterFetch || resetCompletedAfterFetch {
                logDebug("Refresh result discarded - a manual reset is in flight")
                refreshAfterCurrent = true
                return
            }
            for key in response.apiCallKeys {
                usageState.apiLastCalledAt[key] = response.fetchedAt
            }
            // No save here: the whole state (history included) is encoded and
            // written unconditionally a few lines below, and encoding it twice
            // per refresh was pure main-actor work.
            let sorted = sortedByAvailability(response.snapshots, activeProviders: Set(activeAgents.map(\.provider)))
            let errorCount = sorted.filter(\.isError).count
            logDebug("Refresh complete: \(sorted.count) accounts (\(errorCount) errors)")
            for snapshot in sorted where snapshot.isError {
                logDebug("  \(snapshot.provider.displayName): unavailable")
            }
            recordHistory(for: sorted, at: response.fetchedAt)
            evaluateEventsAndNotifications(for: sorted, previous: previousSnapshots, at: response.fetchedAt)
            pruneState(now: response.fetchedAt)
            StateLoader.save(usageState)
            snapshots = sorted
            lastUpdated = Date()
            updateDerivedState(for: sorted)
            autoRedeemResets(in: sorted, at: Date())
            // This refresh started after the reset completed. Release the guard only when the
            // account came back with a fresh, non-error reading; a cached 429 substitute or a
            // failed row must keep auto-redeem blocked.
            let pendingManualResets = manualResetPending.count
            for id in manualResetPending where (manualResetCompletedAt[id] ?? .distantFuture) < startedAt {
                if let snapshot = sorted.first(where: { $0.id == id }),
                   !snapshot.isError,
                   !snapshot.isCached {
                    manualResetPending.remove(id)
                    manualResetAt.removeValue(forKey: id)
                    manualResetCompletedAt.removeValue(forKey: id)
                }
            }
            if manualResetPending.count != pendingManualResets {
                scheduleExpiringResetCheck(at: Date())
            }
            refreshServiceStatus(for: sorted)
        }
    }

    func fetchObservationalSnapshots(forceRefresh: Bool) async -> (snapshots: [AccountSnapshot], observedAt: Date?, freshness: String) {
        if !forceRefresh {
            let ready = snapshots.filter { !$0.isLoadingPlaceholder }
            if !ready.isEmpty {
                return (ready, lastUpdated, "cached")
            }
        }
        guard isNetworkAvailable, let config else {
            return (snapshots.filter { !$0.isLoadingPlaceholder }, lastUpdated, "cached")
        }
        let response = await UsageFetcher.fetch(
            config: config,
            state: usageState,
            previousSnapshots: snapshots,
            minimumRefreshInterval: forceRefresh ? 0 : 60,
            allowsKeychain: allowsKeychainReads,
            allowsKeyCommands: true
        )
        let sorted = sortedByAvailability(response.snapshots, activeProviders: Set(activeAgents.map(\.provider)))
        let allCached = !sorted.isEmpty && sorted.allSatisfy(\.isCached)
        return (sorted, response.fetchedAt, allCached ? "cached" : "fresh")
    }

    func updateDerivedState(for snapshots: [AccountSnapshot]) {
        recommendation = smartRecommendation(for: snapshots)
        statusEntries = menuBarEntries(
            for: snapshots,
            mode: preferences.menuBarMode,
            pinnedProviders: preferences.menuBarPinnedProviders,
            density: preferences.menuBarDensity,
            quotaWindows: preferences.menuBarQuotaWindows,
            accounts: preferences.menuBarAccounts
        )
        // Logo-only is empty on purpose; every other mode falling empty means there is nothing
        // to report yet, and the placeholder keeps the status item from collapsing.
        if statusEntries.isEmpty, preferences.menuBarMode != .logoOnly {
            statusEntries = menuBarPlaceholderEntries()
        }
        syncPublishedState()
        refreshAIInsight(for: snapshots)
        writeWidgetData(for: snapshots)
    }

    func writeWidgetData(for snapshots: [AccountSnapshot]) {
        WidgetDataStore.write(
            entries: statusEntries,
            awaitingInput: activeAgents.filter(\.needsInput).count,
            snapshots: snapshots,
            updatedAt: lastUpdated ?? Date()
        )
    }

    func recordHistory(for snapshots: [AccountSnapshot], at date: Date) {
        let candidates = snapshots.filter { !$0.isError && $0.remainingRatio != nil }
        for snapshot in candidates {
            let last = usageState.history
                .filter { $0.accountID == snapshot.id }
                .max { $0.timestamp < $1.timestamp }
            let shouldAppend = last == nil
                || date.timeIntervalSince(last?.timestamp ?? .distantPast) >= 15 * 60
                || abs((last?.remainingRatio ?? 0) - (snapshot.remainingRatio ?? 0)) >= 0.02
            guard shouldAppend else { continue }
            usageState.history.append(UsageHistoryEntry(
                timestamp: date,
                accountID: snapshot.id,
                accountName: snapshot.name,
                provider: snapshot.provider,
                remainingRatio: snapshot.remainingRatio,
                primary: snapshot.primary
            ))
        }
    }

    func switchBestAccount() {
        let current = recommendation
        guard let target = current.switchTarget else { return }
        appendEvent(
            kind: .switchAccount,
            title: "Smart switch",
            detail: "Switching to \(recommendedAccountName(from: current)).",
            deliveredNotification: false
        )
        switchClaudeAccount(target: target, command: current.switchCommand)
    }

    private func recommendedAccountName(from recommendation: SmartRecommendation) -> String {
        if let accountID = recommendation.accountID,
           let snapshot = snapshots.first(where: { $0.id == accountID }) {
            return snapshot.name
        }
        return recommendation.title
            .replacingOccurrences(of: "Switch to ", with: "")
            .replacingOccurrences(of: "Use ", with: "")
            .replacingOccurrences(of: " now", with: "")
    }

    func switchClaudeAccount(target: String, command: String?) {
        let currentSnapshots = snapshots
        Task {
            let result = await Task.detached {
                Result {
                    try ClaudeSwapRunner.switchTo(target: target, command: command)
                }
            }.value

            switch result {
            case .success:
                appendEvent(kind: .switchAccount, title: "Account switched", detail: "Claude Code switched to \(target).", deliveredNotification: false)
                reloadConfig()
            case .failure(let error):
                DiagnosticLogger.shared.record(.error, component: "account_switch", code: "switch_failed", detail: diagnosticErrorDetail(error))
                appendEvent(kind: .switchAccount, title: "Switch failed", detail: error.localizedDescription, deliveredNotification: false)
                snapshots = currentSnapshots.map { snapshot in
                    guard snapshot.switchTarget == target else { return snapshot }
                    var failed = snapshot
                    failed.isError = true
                    failed.metrics = [MetricLine(label: "Switch", value: error.localizedDescription)] + snapshot.metrics
                    return failed
                }
                // Unlike the success path (reloadConfig() -> refresh() -> this), nothing
                // else recomputes recommendation/menu bar/status cache here - without this
                // they'd keep recommending the now-errored account until the next refresh.
                updateDerivedState(for: snapshots)
            }
        }
    }
}
