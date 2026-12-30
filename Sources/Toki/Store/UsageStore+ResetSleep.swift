import Foundation

enum ResetSleepMode: String, CaseIterable, Codable {
    case onWake
    case keepAwake
    case scheduleWake

    var label: String {
        switch self {
        case .onWake: "Check after wake"
        case .keepAwake: "Stay awake during expiry window"
        case .scheduleWake: "Wake for expiry window"
        }
    }

    var detail: String {
        switch self {
        case .onWake: "Recheck your enabled rules when the Mac wakes."
        case .keepAwake: "Prevent idle sleep while a credit is close to expiry."
        case .scheduleWake: "Wake before an expiry window. One-time admin setup."
        }
    }
}

struct ResetExpiryCandidate {
    let expiry: Date
    let retryAt: Date?
}

struct ResetExpiryPlan {
    let nextCheck: Date?
    let holdUntil: Date?
    let scheduledWake: Date?

    init(candidates: [ResetExpiryCandidate], inFlightExpiries: [Date], minutes: Int, mode: ResetSleepMode, now: Date) {
        var checks: [Date] = []
        var holds = inFlightExpiries.filter { $0 > now }
        var wakes: [Date] = []
        for candidate in candidates where candidate.expiry > now {
            let start = candidate.expiry.addingTimeInterval(-Double(minutes) * 60)
            let check = max(start, candidate.retryAt ?? start)
            guard check < candidate.expiry else { continue }
            if check > now { checks.append(check) }

            // Give macOS and the network time to come back before the expiry rule matches.
            let wake = Date(timeIntervalSince1970: ceil(start.timeIntervalSince1970 - 30))
            let holdFrom = mode == .scheduleWake ? wake : start
            if holdFrom <= now { holds.append(candidate.expiry) }
            if mode == .scheduleWake, wake > now {
                wakes.append(wake)
                checks.append(wake)
            }
        }
        nextCheck = checks.min()
        holdUntil = mode == .onWake ? nil : holds.max()
        scheduledWake = wakes.min()
    }
}

func unredeemedExpiringResetCredits(in snapshot: AccountSnapshot, lastExpiry: Date?, lastGrantID: String?, now: Date) -> [(expiry: Date, key: ExpiringResetKey)] {
    guard canAutoRedeemReset(snapshot.provider), !snapshot.isError, canRedeemCodexReset(snapshot) else { return [] }
    let grants: [(Date?, String?)]
    if snapshot.provider == .codex, !snapshot.resetCreditGrants.isEmpty {
        grants = snapshot.resetCreditGrants.compactMap { grant in
            guard let id = grant.redemptionID, !id.isEmpty, grant.count > 0 else { return nil }
            return (grant.expiry, id)
        }
    } else if snapshot.provider == .claudeCode, !snapshot.resetCreditGroups.isEmpty {
        grants = snapshot.resetCreditGroups.filter(\.canRedeemNow).map { ($0.expiry, $0.grantID) }
    } else if snapshot.resetCreditsAvailable > 0 {
        grants = [(snapshot.resetCreditExpiry, snapshot.resetCreditGroups.first?.grantID)]
    } else {
        grants = []
    }
    return grants.compactMap { expiry, id in
        guard let expiry, isUnredeemedExpiry(expiry, grantID: id, lastExpiry: lastExpiry, lastGrantID: lastGrantID, now: now) else { return nil }
        return (expiry, ExpiringResetKey(expiry: expiry, grantID: id))
    }
}

extension UsageStore {
    func refreshResetsAfterWake() {
        guard preferences.autoResetEnabled else { return }
        autoRedeemResets(in: snapshots, at: Date())
        refreshOnceIdle()
    }

    func scheduleExpiringResetCheck(at date: Date) {
        expiringResetTimer?.invalidate()
        expiringResetTimer = nil
        guard preferences.autoResetEnabled, let minutes = preferences.autoResetMinutesBeforeExpiry,
              (1...60).contains(minutes) else {
            updateResetPower(holdUntil: nil, wakeAt: nil, schedulingEnabled: false)
            return
        }

        let candidates = snapshots.flatMap { snapshot -> [ResetExpiryCandidate] in
            guard !manualResetPending.contains(snapshot.id), resetCapableAccount(for: snapshot) != nil else { return [] }
            return unredeemedExpiringResetCredits(
                in: snapshot,
                lastExpiry: usageState.autoRedeemedExpiries[snapshot.id],
                lastGrantID: usageState.autoRedeemedGrantIDs[snapshot.id],
                now: date
            ).compactMap { expiry, key in
                if case .grant(let id) = key, let guardedUntil = usageState.guardedResetGrants[snapshot.id]?[id],
                   guardedUntil > date { return nil }
                let retry = autoRedeemRetryTimes[AutoRedeemRetryKey(accountID: snapshot.id, expiryCredit: key)]
                let retryAt = [retry, resetPreflightBackoff[snapshot.id]].compactMap { $0 }.max()
                return ResetExpiryCandidate(expiry: expiry, retryAt: retryAt)
            }
        }
        let plan = ResetExpiryPlan(
            candidates: candidates, inFlightExpiries: Array(expiringRedeems.values),
            minutes: minutes, mode: preferences.autoResetSleepMode, now: date
        )
        updateResetPower(holdUntil: plan.holdUntil, wakeAt: plan.scheduledWake, schedulingEnabled: preferences.autoResetSleepMode == .scheduleWake)
        guard let nextCheck = plan.nextCheck else { return }

        // A polling refresh can miss a short expiry window, especially just after sleep.
        let timer = Timer(fire: nextCheck, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.autoRedeemResets(in: self.snapshots, at: Date())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        expiringResetTimer = timer
    }

    private func updateResetPower(holdUntil: Date?, wakeAt: Date?, schedulingEnabled: Bool) {
        resetPower?.holdIdleSleep(until: holdUntil)
        resetPower?.updateWake(to: wakeAt, schedulingEnabled: schedulingEnabled) { [weak self] status in
            guard let self, resetWakeStatus != status else { return }
            resetWakeStatus = status
        }
    }
}
