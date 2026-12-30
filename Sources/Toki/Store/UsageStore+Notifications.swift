import AppKit
import Foundation

extension UsageStore {
    func updatePreferences(_ next: AppPreferences) {
        let previous = preferences
        preferences = next
        usageState.preferences = next
        StateLoader.save(usageState)
        updateDerivedState(for: snapshots)
        if autoResetSettingsChanged(from: previous, to: next) {
            autoRedeemResets(in: snapshots, at: Date())
        }
    }

    func updatePreferencesThrowing(_ next: AppPreferences) throws {
        let previous = preferences
        var nextState = usageState
        nextState.preferences = next
        try StateLoader.saveThrowing(nextState)
        usageState = nextState
        preferences = next
        updateDerivedState(for: snapshots)
        if autoResetSettingsChanged(from: previous, to: next) {
            autoRedeemResets(in: snapshots, at: Date())
        }
    }

    private func autoResetSettingsChanged(from previous: AppPreferences, to next: AppPreferences) -> Bool {
        previous.autoResetEnabled != next.autoResetEnabled
            || previous.autoResetWeeklyPercentLeft != next.autoResetWeeklyPercentLeft
            || previous.autoResetWeeklyMinHoursRemaining != next.autoResetWeeklyMinHoursRemaining
            || previous.autoResetMinutesBeforeExpiry != next.autoResetMinutesBeforeExpiry
            || previous.autoResetSleepMode != next.autoResetSleepMode
    }

    func setDND(_ isEnabled: Bool) {
        var next = preferences
        next.dndEnabled = isEnabled
        updatePreferences(next)
        appendEvent(
            kind: .notification,
            title: isEnabled ? "DND enabled" : "DND disabled",
            detail: isEnabled ? "Notifications will be recorded but not delivered." : "Notifications can be delivered again.",
            deliveredNotification: false
        )
    }

    func clearEvents() {
        eventGeneration += 1
        events = []
        usageState.events = []
        usageState.eventLastRecordedAt = [:]
        StateLoader.save(usageState)
    }

    func evaluateEventsAndNotifications(for snapshots: [AccountSnapshot], previous: [AccountSnapshot], at date: Date) {
        // uniquingKeysWith: a synthetic snapshot id (e.g. OpenCode's fixed auto-detected
        // id) could collide with a hand-picked config id - that should never crash
        // notification evaluation.
        let previousByID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        // Expired rows are errors, so the quota checks below cannot warn about
        // them. Avoid account identifiers in the lock-screen notification.
        for snapshot in snapshots where snapshot.provider == .claudeCode && snapshot.isSignInExpired {
            guard previousByID[snapshot.id]?.isSignInExpired != true else { continue }
            notifyOrRecord(
                key: "claudeSignInExpired:\(snapshot.id)",
                kind: .notification,
                title: "Claude Code sign-in expired",
                detail: "Quota checks and resets for this account are paused. Open Claude Code or try /status, then refresh Toki.",
                at: date
            )
        }
        for snapshot in snapshots where !snapshot.isError {
            guard let ratio = snapshot.remainingRatio else { continue }
            let previousSnapshot = previousByID[snapshot.id]
            // A loading/error row has no ratio. Fall back to the last valid reading so a
            // still-low account does not look like it recovered and re-fire the alert, while
            // a genuinely first reading is still treated as a crossing.
            let previousRatio = previousSnapshot?.remainingRatio ?? lastValidRatios[snapshot.id]
            let hadValidReading = previousRatio != nil
            if ratio <= preferences.lowQuotaThreshold,
               !hadValidReading || previousRatio! > preferences.lowQuotaThreshold {
                notifyOrRecord(
                    key: "lowQuota:\(snapshot.id)",
                    kind: .lowQuota,
                    title: "\(snapshot.name) is low",
                    detail: "\(snapshot.name) has \(percentText(ratio)) quota remaining.",
                    at: date
                )
            } else if ratio >= preferences.lowQuotaThreshold + 0.20,
                      let previousRatio,
                      previousRatio <= preferences.lowQuotaThreshold {
                notifyOrRecord(
                    key: "recovered:\(snapshot.id)",
                    kind: .recovered,
                    title: "\(snapshot.name) recovered",
                    detail: "\(snapshot.name) is back to \(percentText(ratio)) remaining.",
                    at: date
                )
            }
            lastValidRatios[snapshot.id] = ratio
        }

        guard let session else { return }
        for snapshot in snapshots where !snapshot.isError {
            guard let current = snapshot.remainingRatio,
                  let starting = session.startingRemainingRatios[snapshot.id] else { continue }
            let burned = starting - current
            if current <= preferences.sessionWarningThreshold || burned >= 0.30 {
                notifyOrRecord(
                    key: "session:\(snapshot.id)",
                    kind: .session,
                    title: "Session quota warning",
                    detail: "\(snapshot.name) has \(percentText(current)) left after burning \(percentText(max(0, burned))).",
                    at: date
                )
            }
        }
    }

    // The setup checklist's notification step. It asks macOS for permission first, which is the
    // whole point of the row: bringing that prompt forward to a moment the user chose, rather
    // than letting it arrive with the first low-quota warning. Then it sends one, so a granted
    // permission is confirmed by something actually appearing.
    // Awaitable so the checklist's "allow all" pass can put this dialog up and wait for the
    // answer before moving to the next one, the way every other request in that pass does.
    func sendTestNotification() async {
        let authorization = await NotificationDelivery.requestAuthorization()
        notificationAuthorization = authorization

        guard authorization.allowsDelivery else {
            appendEvent(
                kind: .notification,
                title: "Test notification",
                detail: "Not sent. \(authorization.deliveryBlocker ?? "")",
                deliveredNotification: false
            )
            return
        }

        let detail = "Toki will tell you here when quota runs low or an agent is waiting on you."
        let failure = await NotificationDelivery.deliver(title: "Toki notifications are on", body: detail)
        appendEvent(
            kind: .notification,
            title: "Test notification",
            // "Handed to macOS", not "shown": whether it draws is macOS's call and is not
            // observable from here.
            detail: failure.map { "Not sent. \($0)" }
                ?? "Sent to macOS. If nothing appeared, check Toki under System Settings › Notifications.",
            deliveredNotification: failure == nil
        )
    }

    /// Announces agents that have just started waiting, one notification per episode.
    ///
    /// These bypass the notification cooldown on purpose: the cooldown exists to stop quota
    /// warnings repeating, while a waiting agent is deduped by episode in the tracker. A
    /// 90-minute window here would silence the second agent to block in an hour, which is
    /// the exact interruption this is meant to prevent. DND and the notifications toggle
    /// still apply, and every announcement - delivered or suppressed - lands in Events.
    func notifyNewlyWaitingAgents(in agents: [ActiveAgent], at date: Date = Date()) {
        for notification in agentAttentionTracker.newlyWaiting(in: agents) {
            notifyOrRecord(
                key: "agentAttention:\(notification.identity.rawValue)",
                kind: .agentAttention,
                title: notification.title,
                detail: notification.body,
                at: date,
                bypassesCooldown: true,
                userInfo: [NotificationDelivery.agentIdentityUserInfoKey: notification.identity.rawValue],
                categoryIdentifier: NotificationDelivery.agentAttentionCategoryIdentifier,
                threadIdentifier: notification.identity.rawValue
            )
        }
    }

    /// Lands a notification click on its agent. Returns false when the agent is no longer
    /// in the scan - it finished, was closed, or Toki has only just launched and has not
    /// scanned yet - so the caller can show the Agents tab instead of doing nothing. A
    /// fresh scan is kicked off either way, since the click is evidence the list matters.
    @discardableResult
    func openWaitingAgent(identityRawValue: String) -> Bool {
        refreshActiveAgents()
        guard let agent = activeAgents.first(where: {
            AgentAttentionIdentity(agent: $0).rawValue == identityRawValue
        }) else {
            return false
        }
        ActiveAgentNavigator.navigate(to: agent)
        return true
    }

    func notifyOrRecord(
        key: String,
        kind: TokiEventKind,
        title: String,
        detail: String,
        at date: Date,
        bypassesCooldown: Bool = false,
        userInfo: [String: String] = [:],
        categoryIdentifier: String? = nil,
        threadIdentifier: String? = nil
    ) {
        let canAttemptDelivery = preferences.notificationsEnabled && !preferences.dndEnabled
        if !bypassesCooldown {
            let cooldown = TimeInterval(max(preferences.notificationCooldownMinutes, 5) * 60)
            // DND records the event but must not spend the delivery cooldown: otherwise turning
            // DND off leaves the user waiting out a window in which nothing was delivered.
            let cooldownKey = canAttemptDelivery ? key : "dnd:\(key)"
            if let last = usageState.eventLastRecordedAt[cooldownKey],
               date.timeIntervalSince(last) < cooldown {
                return
            }
            usageState.eventLastRecordedAt[cooldownKey] = date
        }
        guard canAttemptDelivery else {
            appendEvent(
                kind: kind,
                title: title,
                detail: preferences.dndEnabled ? "DND: \(detail)" : "Notifications disabled: \(detail)",
                deliveredNotification: false,
                at: date
            )
            return
        }

        let generation = eventGeneration
        deliverNotification(
            title: title,
            detail: detail,
            userInfo: userInfo,
            categoryIdentifier: categoryIdentifier,
            threadIdentifier: threadIdentifier
        ) { delivered, failureDetail in
            guard generation == self.eventGeneration else { return }
            self.appendEvent(
                kind: kind,
                title: title,
                detail: delivered ? detail : "Not delivered: \(failureDetail ?? detail)",
                deliveredNotification: delivered,
                at: date
            )
        }
    }

    private func deliverNotification(
        title: String,
        detail: String,
        userInfo: [String: String] = [:],
        categoryIdentifier: String? = nil,
        threadIdentifier: String? = nil,
        completion: @escaping @MainActor (Bool, String?) -> Void
    ) {
        Task { @MainActor in
            let failure = await NotificationDelivery.deliver(
                title: title,
                body: detail,
                userInfo: userInfo,
                categoryIdentifier: categoryIdentifier,
                threadIdentifier: threadIdentifier
            )
            // Cached so the checklist and the next delivery can read where things stand
            // without another round trip to macOS.
            notificationAuthorization = await NotificationDelivery.authorizationStatus()
            completion(failure == nil, failure)
        }
    }

    func appendEvent(
        kind: TokiEventKind,
        title: String,
        detail: String,
        deliveredNotification: Bool,
        at date: Date = Date()
    ) {
        usageState.events.append(TokiEvent(
            timestamp: date,
            kind: kind,
            title: title,
            detail: detail,
            deliveredNotification: deliveredNotification
        ))
        pruneState(now: date)
        StateLoader.save(usageState)
        syncPublishedState()
    }

    func pruneState(now: Date) {
        let retention = TimeInterval(max(preferences.historyRetentionDays, 1) * 24 * 60 * 60)
        usageState.history = Array(usageState.history
            .filter { now.timeIntervalSince($0.timestamp) <= retention }
            .suffix(720))
        usageState.events = Array(usageState.events.suffix(160))
        usageState.autoRedeemedWindowEnds = usageState.autoRedeemedWindowEnds.filter { now.timeIntervalSince($0.value) <= 86_400 }
        usageState.autoRedeemedExpiries = usageState.autoRedeemedExpiries.filter { now.timeIntervalSince($0.value) <= 86_400 }
        let validAccounts = Set(usageState.autoRedeemedExpiries.keys)
        usageState.autoRedeemedGrantIDs = usageState.autoRedeemedGrantIDs.filter { validAccounts.contains($0.key) }
        usageState.guardedResetGrants = usageState.guardedResetGrants.compactMapValues { grants in
            let active = grants.filter { $0.value > now }
            return active.isEmpty ? nil : active
        }
    }
}
