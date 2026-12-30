import Foundation
import SwiftUI

func usageFromRemaining(_ account: AccountConfig) -> Double {
    max((account.limit ?? 0) - (account.remaining ?? 0), 0)
}

func resetAnchorDate(for account: AccountConfig) -> Date? {
    guard let resetAnchor = account.resetAnchor else { return nil }
    return ISO8601DateFormatter().date(from: resetAnchor)
}

func nextResetDate(for account: AccountConfig, state: AccountUsageState?) -> Date? {
    guard let resetEveryHours = account.resetEveryHours, resetEveryHours > 0 else { return nil }
    let window = resetEveryHours * 3600
    let anchor = state?.lastResetAt ?? resetAnchorDate(for: account) ?? Date()
    let elapsed = max(Date().timeIntervalSince(anchor), 0)
    let windowsElapsed = floor(elapsed / window) + 1
    return anchor.addingTimeInterval(windowsElapsed * window)
}

// Cards are grouped first by whether there's anything useful to show: a real quota
// (tier 0), then agent-detection-only providers with an active session right now
// (tier 1, since there's at least a live signal), then agent-detection-only providers
// sitting idle (tier 2). Everything else (error state, remaining ratio) only breaks
// ties within a tier - it never lets an idle no-API card outrank a real quota card.
func sortedByAvailability(_ snapshots: [AccountSnapshot], activeProviders: Set<Provider> = []) -> [AccountSnapshot] {
    snapshots.enumerated()
        .sorted { lhs, rhs in
            let left = lhs.element
            let right = rhs.element

            let leftTier = availabilityTier(for: left, activeProviders: activeProviders)
            let rightTier = availabilityTier(for: right, activeProviders: activeProviders)
            if leftTier != rightTier {
                return leftTier < rightTier
            }

            if left.isError != right.isError {
                return !left.isError
            }

            let leftRemaining = left.remainingRatio
            let rightRemaining = right.remainingRatio
            if (leftRemaining == nil) != (rightRemaining == nil) {
                return leftRemaining != nil
            }

            if let leftRemaining, let rightRemaining, leftRemaining != rightRemaining {
                return leftRemaining > rightRemaining
            }

            let leftActive = activeProviders.contains(left.provider)
            let rightActive = activeProviders.contains(right.provider)
            if leftActive != rightActive {
                return leftActive
            }

            return lhs.offset < rhs.offset
        }
        .map(\.element)
}

private func availabilityTier(for snapshot: AccountSnapshot, activeProviders: Set<Provider>) -> Int {
    if !snapshot.isAgentDetectionOnly { return 0 }
    return activeProviders.contains(snapshot.provider) ? 1 : 2
}

func menuBarEntries(
    for snapshots: [AccountSnapshot],
    mode: MenuBarDisplayMode = .smart,
    pinnedProviders: [Provider] = [],
    density: MenuBarDensity = .comfortable,
    quotaWindows: [String: String] = [:],
    accounts: [String: String] = [:]
) -> [MenuBarStatusEntry] {
    // Logo-only asks for no readout at all, so the break suggestion - which is a readout -
    // would defeat the point of picking it.
    if mode != .logoOnly, allTrackedQuotaExhausted(snapshots) {
        let suggestion = currentBreakSuggestion()
        return [MenuBarStatusEntry(provider: .manual, value: suggestion.menuBarText, leadingText: suggestion.emoji)]
    }

    switch mode {
    case .smart:
        return smartMenuBarEntries(for: snapshots, quotaWindows: quotaWindows, accounts: accounts)
    case .lowest:
        return lowestMenuBarEntries(for: snapshots, quotaWindows: quotaWindows)
    case .pinned:
        return pinnedMenuBarEntries(
            for: snapshots,
            pinnedProviders: pinnedProviders,
            density: density,
            quotaWindows: quotaWindows,
            accounts: accounts
        )
    case .logoOnly:
        return []
    }
}

/// The account that represents `provider` in the menu bar.
///
/// An explicit choice always wins while that account still exists. Otherwise the account with
/// the least quota left is picked: with several Codex homes, the first one in config order
/// used to claim the segment even when another was nearly spent, which hid the number that
/// matters. Accounts that are erroring are never candidates, and an account that is out of
/// quota only stands in when every sibling is out too, so the provider doesn't look empty
/// while another account could keep working.
func menuBarAccount(
    for provider: Provider,
    among snapshots: [AccountSnapshot],
    preferredAccountID: String?,
    preferredWindow: String? = nil,
    preferActive: Bool = false,
    requireQuota: Bool = false,
    matching: ((AccountSnapshot) -> Bool)? = nil
) -> AccountSnapshot? {
    let candidates = snapshots.filter { snapshot in
        !snapshot.isError && (matching?(snapshot) ?? (snapshot.provider == provider))
    }
    guard !candidates.isEmpty else { return nil }
    if let preferredAccountID,
       let chosen = candidates.first(where: { $0.id == preferredAccountID }) {
        return chosen
    }
    if preferActive,
       let active = candidates.first(where: { $0.switchTarget == nil && ($0.remainingRatio ?? 1) > 0 }) {
        return active
    }
    let withQuota = candidates.filter { ($0.remainingRatio ?? 1) > 0 }
    let pool = withQuota.isEmpty ? candidates : withQuota
    if requireQuota, withQuota.isEmpty { return nil }

    // Ties keep snapshot order so an unchanged refresh can't make the segment flip accounts.
    var best: AccountSnapshot?
    var bestLeft: Double?
    for snapshot in pool {
        guard let left = menuBarRemaining(snapshot, preferredWindow: preferredWindow) else { continue }
        if bestLeft == nil || left < bestLeft! {
            best = snapshot
            bestLeft = left
        }
    }
    return best ?? pool.first
}

private func menuBarRemaining(_ snapshot: AccountSnapshot, preferredWindow: String?) -> Double? {
    if let window = displayQuotaWindow(for: snapshot, preferredWindow: preferredWindow) {
        return Double(window.percentLeft) / 100
    }
    return snapshot.remainingRatio
}

// Pinned providers are shown in the order they were pinned rather than in snapshot order, so
// the readout keeps a stable left-to-right layout as quotas move around. A pin that matches no
// connected account is skipped, and pinning nothing falls back to Smart rather than leaving a
// bare status item that looks broken.
private func pinnedMenuBarEntries(
    for snapshots: [AccountSnapshot],
    pinnedProviders: [Provider],
    density: MenuBarDensity,
    quotaWindows: [String: String],
    accounts: [String: String]
) -> [MenuBarStatusEntry] {
    guard !pinnedProviders.isEmpty else {
        return smartMenuBarEntries(for: snapshots, quotaWindows: quotaWindows, accounts: accounts)
    }

    var displayed = Set<String>()
    let entries = pinnedProviders.compactMap { provider -> MenuBarStatusEntry? in
        let match = menuBarAccount(
            for: provider,
            among: snapshots,
            preferredAccountID: accounts[provider.rawValue],
            preferredWindow: quotaWindows[provider.rawValue],
            preferActive: provider.isClaudeAccount
        )
        guard let match else { return nil }
        guard displayed.insert("\(match.provider.rawValue):\(match.id)").inserted else { return nil }
        return menuBarEntry(for: match, preferredWindow: quotaWindows[match.provider.rawValue])
    }

    // The density owns the cap, so what the settings panel promises and what the bar draws
    // cannot drift apart.
    return Array(entries.prefix(density.maxSegments))
}

private func smartMenuBarEntries(
    for snapshots: [AccountSnapshot],
    quotaWindows: [String: String],
    accounts: [String: String]
) -> [MenuBarStatusEntry] {
    // Smart names the account a person is actually working in, so the Claude slot keeps the
    // active login rather than jumping to whichever sibling has less quota.
    let claude = menuBarAccount(
        for: .claudeCode,
        among: snapshots,
        preferredAccountID: accounts[Provider.claudeCode.rawValue],
        preferredWindow: quotaWindows[Provider.claudeCode.rawValue],
        preferActive: true,
        requireQuota: true,
        matching: { $0.provider.isClaudeAccount }
    )
    let codex = menuBarAccount(
        for: .codex,
        among: snapshots,
        preferredAccountID: accounts[Provider.codex.rawValue],
        preferredWindow: quotaWindows[Provider.codex.rawValue],
        requireQuota: true
    )

    let quotaSegments = [claude, codex].compactMap { $0 }

    // Cost-based providers (Pi) have no quota percentage, so they're never picked as the
    // Claude/Codex quota segments above and would otherwise be invisible in the menu bar - even
    // for a Pi-only user, who'd be left staring at the "-- / --" placeholder.
    let costSegments = snapshots.filter { !$0.isError && $0.remainingRatio == nil && $0.menuBarValue != nil }

    // Hard-cap Smart mode at two segments. The status item's width grows with each segment, and
    // a too-wide item is silently dropped by macOS on a crowded or notched menu bar - so a third
    // (cost) segment could make the whole icon vanish. Quota providers take priority; a cost
    // provider only fills a remaining slot, so a Pi-only user still sees Pi while a
    // Claude+Codex+Pi user stays at two.
    let segments = Array((quotaSegments + costSegments).prefix(2))

    return segments.map { menuBarEntry(for: $0, preferredWindow: quotaWindows[$0.provider.rawValue]) }
}

private func lowestMenuBarEntries(for snapshots: [AccountSnapshot], quotaWindows: [String: String]) -> [MenuBarStatusEntry] {
    let candidates = snapshots
        .filter { !$0.isError && $0.remainingRatio != nil && ($0.remainingRatio ?? 0) > 0 }
    let lowest = candidates.min { lhs, rhs in
        let left = displayQuotaWindow(for: lhs, preferredWindow: quotaWindows[lhs.provider.rawValue])
        let right = displayQuotaWindow(for: rhs, preferredWindow: quotaWindows[rhs.provider.rawValue])
        return (left.map { Double($0.percentLeft) / 100 } ?? lhs.remainingRatio ?? 1)
            < (right.map { Double($0.percentLeft) / 100 } ?? rhs.remainingRatio ?? 1)
    }
    return lowest.map { [menuBarEntry(for: $0, preferredWindow: quotaWindows[$0.provider.rawValue])] } ?? []
}

func menuBarPlaceholderEntries() -> [MenuBarStatusEntry] {
    [
        MenuBarStatusEntry(provider: .claudeCode, value: "--"),
        MenuBarStatusEntry(provider: .codex, value: "--")
    ]
}

func displayQuotaWindow(for snapshot: AccountSnapshot, preferredWindow: String? = nil) -> RateLimitWindow? {
    let windows = snapshot.planWindows
    return windows.first { $0.label == preferredWindow }
        ?? windows.min {
            if $0.percentLeft != $1.percentLeft { return $0.percentLeft < $1.percentLeft }
            return $0.label == "7d" && $1.label != "7d"
        }
}

func weeklyQuotaWindow(among windows: [RateLimitWindow]) -> RateLimitWindow? {
    windows.first { $0.label == "7d" }
}

func weeklyQuotaWindow(for snapshot: AccountSnapshot) -> RateLimitWindow? {
    weeklyQuotaWindow(among: [snapshot.primaryWindow, snapshot.secondaryWindow].compactMap { $0 })
}

func canAutoRedeemReset(_ provider: Provider) -> Bool {
    provider == .claudeCode || provider == .codex
}

func canRedeemCodexReset(_ snapshot: AccountSnapshot) -> Bool {
    snapshot.provider != .codex || (!snapshot.isError && snapshot.codexIdentity != nil)
}

/// For Claude auto-reset, selects the most helpful standard reset credit to clear weekly rate limits.
func bestWeeklyResetGroup(in snapshot: AccountSnapshot) -> ResetCreditGroup? {
    let standardGroups = snapshot.resetCreditGroups.filter { group in
        group.kind == .standard
            && group.canRedeemNow
            && group.clears.contains(where: { $0.lowercased() == "seven_day" })
    }
    return standardGroups.min { ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture) }
}

func isUnredeemedExpiry(_ expiry: Date, grantID: String?, lastExpiry: Date?, lastGrantID: String?, now: Date) -> Bool {
    guard expiry > now else { return false }
    guard let lastExpiry, abs(expiry.timeIntervalSince(lastExpiry)) < 1 else { return true }
    guard let grantID, let lastGrantID else { return false }
    return grantID != lastGrantID
}

enum ExpiringResetKey: Hashable {
    case grant(String)
    case expiry(Date)

    init(expiry: Date, grantID: String?) {
        self = grantID.map(Self.grant) ?? .expiry(expiry)
    }
}

/// For Claude auto-reset, selects the most helpful expiring reset credit.
func bestExpiringResetGroup(
    in snapshot: AccountSnapshot,
    minutesBeforeExpiry minutes: Int,
    lastRedeemedExpiry: Date?,
    lastRedeemedGrantID: String? = nil,
    blockedCredits: Set<ExpiringResetKey> = [],
    now: Date
) -> ResetCreditGroup? {
    let candidates = snapshot.resetCreditGroups.filter { group in
        guard group.canRedeemNow,
              let expiry = group.expiry,
              !blockedCredits.contains(ExpiringResetKey(expiry: expiry, grantID: group.grantID)),
              expiry.timeIntervalSince(now) <= TimeInterval(minutes * 60) else {
            return false
        }
        return isUnredeemedExpiry(expiry, grantID: group.grantID, lastExpiry: lastRedeemedExpiry, lastGrantID: lastRedeemedGrantID, now: now)
    }
    guard !candidates.isEmpty else { return nil }

    return candidates.min { g1, g2 in
        let exp1 = g1.expiry ?? .distantFuture
        let exp2 = g2.expiry ?? .distantFuture
        if exp1 != exp2 {
            return exp1 < exp2
        }
        if g1.kind != g2.kind {
            let fableWindow = snapshot.modelWindows.first { $0.label.lowercased().contains("fable") }
            let weeklyWindow = weeklyQuotaWindow(for: snapshot)
            let fableLeft = fableWindow?.percentLeft ?? 100
            let weeklyLeft = weeklyWindow?.percentLeft ?? 100
            if fableLeft < weeklyLeft {
                return g1.kind == .fable
            } else if weeklyLeft < fableLeft {
                return g1.kind == .standard
            }
            return g1.kind == .fable
        }
        return false
    }
}

func bestExpiringCodexGrant(
    in snapshot: AccountSnapshot,
    minutesBeforeExpiry minutes: Int,
    lastRedeemedExpiry: Date?,
    lastRedeemedGrantID: String? = nil,
    blockedCredits: Set<ExpiringResetKey> = [],
    now: Date
) -> ResetGrantItem? {
    snapshot.resetCreditGrants.first { grant in
        guard grant.count > 0,
              let currentGrantID = grant.redemptionID,
              !currentGrantID.isEmpty,
              let expiry = grant.expiry,
              !blockedCredits.contains(.grant(currentGrantID)),
              expiry.timeIntervalSince(now) <= TimeInterval(minutes * 60) else {
            return false
        }
        return isUnredeemedExpiry(expiry, grantID: currentGrantID, lastExpiry: lastRedeemedExpiry, lastGrantID: lastRedeemedGrantID, now: now)
    }
}

func shouldAutoRedeemReset(
    _ snapshot: AccountSnapshot,
    weeklyPercentLeft threshold: Int,
    minimumHoursRemaining: Int,
    lastRedeemedWindowEnd: Date?,
    now: Date
) -> Bool {
    guard canAutoRedeemReset(snapshot.provider),
          canRedeemCodexReset(snapshot),
          !snapshot.isError else {
        return false
    }
    if snapshot.provider == .claudeCode && !snapshot.resetCreditGroups.isEmpty {
        guard bestWeeklyResetGroup(in: snapshot) != nil else {
            return false
        }
    } else {
        guard snapshot.resetCreditsAvailable > 0 else {
            return false
        }
    }
    guard let weekly = weeklyQuotaWindow(for: snapshot),
          let windowEnd = weekly.resetAt,
          autoRedeemConditionHolds(
              .weeklyAtOrBelow(threshold, minimumHoursRemaining: minimumHoursRemaining),
              weeklyWindow: weekly,
              soonestExpiry: nil,
              now: now
          ) else {
        return false
    }
    guard let lastRedeemedWindowEnd else {
        return true
    }
    // An hour of slack so a reset time that drifts between reads still counts as the same window.
    return windowEnd > lastRedeemedWindowEnd.addingTimeInterval(3600)
}

func shouldRedeemExpiringReset(
    _ snapshot: AccountSnapshot,
    minutesBeforeExpiry minutes: Int,
    lastRedeemedExpiry: Date?,
    lastRedeemedGrantID: String? = nil,
    blockedCredits: Set<ExpiringResetKey> = [],
    now: Date
) -> Bool {
    guard canAutoRedeemReset(snapshot.provider),
          canRedeemCodexReset(snapshot),
          !snapshot.isError else {
        return false
    }
    if snapshot.provider == .claudeCode && !snapshot.resetCreditGroups.isEmpty {
        return bestExpiringResetGroup(
            in: snapshot,
            minutesBeforeExpiry: minutes,
            lastRedeemedExpiry: lastRedeemedExpiry,
            lastRedeemedGrantID: lastRedeemedGrantID,
            blockedCredits: blockedCredits,
            now: now
        ) != nil
    }
    if snapshot.provider == .codex && !snapshot.resetCreditGrants.isEmpty {
        return bestExpiringCodexGrant(
            in: snapshot,
            minutesBeforeExpiry: minutes,
            lastRedeemedExpiry: lastRedeemedExpiry,
            lastRedeemedGrantID: lastRedeemedGrantID,
            blockedCredits: blockedCredits,
            now: now
        ) != nil
    }
    guard snapshot.resetCreditsAvailable > 0,
          let expiry = snapshot.resetCreditExpiry,
          !blockedCredits.contains(ExpiringResetKey(expiry: expiry, grantID: snapshot.resetCreditGroups.first?.grantID)),
          expiry.timeIntervalSince(now) <= TimeInterval(minutes * 60) else {
        return false
    }
    return isUnredeemedExpiry(expiry, grantID: snapshot.resetCreditGroups.first?.grantID, lastExpiry: lastRedeemedExpiry, lastGrantID: lastRedeemedGrantID, now: now)
}

enum AutoRedeemCondition: Equatable, Sendable {
    case weeklyAtOrBelow(Int, minimumHoursRemaining: Int, expectedWindowEnd: Date? = nil)
    case expiringBy(Date)
}

struct AutoRedeemClaim: Equatable {
    enum Trigger: String, CaseIterable {
        case weekly
        case expiry
    }

    let trigger: Trigger
    let condition: AutoRedeemCondition
    let guardDate: Date
    let detail: String
    var creditID: String? = nil
}

func autoRedeemConditionHolds(_ condition: AutoRedeemCondition, weeklyWindow: RateLimitWindow?, soonestExpiry: Date?, now: Date) -> Bool {
    switch condition {
    case .weeklyAtOrBelow(let threshold, let minimumHoursRemaining, let expectedWindowEnd):
        guard (0...99).contains(threshold),
              (1...168).contains(minimumHoursRemaining),
              let weeklyWindow,
              let resetAt = weeklyWindow.resetAt,
              resetAt > now.addingTimeInterval(TimeInterval(minimumHoursRemaining) * 3600) else {
            return false
        }
        if let expectedWindowEnd {
            guard abs(resetAt.timeIntervalSince(expectedWindowEnd)) <= 3600 else {
                return false
            }
        }
        return weeklyWindow.percentLeft <= threshold
    case .expiringBy(let deadline):
        guard let soonestExpiry else {
            return false
        }
        return soonestExpiry > now && soonestExpiry <= deadline
    }
}

func autoRedeemClaim(
    for snapshot: AccountSnapshot,
    preferences: AppPreferences,
    lastRedeemedWindowEnd: Date?,
    lastRedeemedExpiry: Date?,
    lastRedeemedGrantID: String? = nil,
    blockedTriggers: Set<AutoRedeemClaim.Trigger>,
    blockedExpiryCredits: Set<ExpiringResetKey> = [],
    now: Date
) -> AutoRedeemClaim? {
    guard preferences.autoResetEnabled else {
        return nil
    }
    if !blockedTriggers.contains(.weekly),
       let threshold = preferences.autoResetWeeklyPercentLeft,
       shouldAutoRedeemReset(
           snapshot,
           weeklyPercentLeft: threshold,
           minimumHoursRemaining: preferences.autoResetWeeklyMinHoursRemaining,
           lastRedeemedWindowEnd: lastRedeemedWindowEnd,
           now: now
       ),
       let weekly = weeklyQuotaWindow(for: snapshot),
       let windowEnd = weekly.resetAt {
        let chosenCreditID: String? = {
            if snapshot.provider == .claudeCode && !snapshot.resetCreditGroups.isEmpty {
                return bestWeeklyResetGroup(in: snapshot)?.grantID
            }
            if snapshot.provider == .codex {
                return snapshot.resetCreditGrants.first?.redemptionID
            }
            return snapshot.resetCreditGroups.first?.grantID
        }()
        if chosenCreditID.map({ blockedExpiryCredits.contains(.grant($0)) }) != true {
            return AutoRedeemClaim(
                trigger: .weekly,
                condition: .weeklyAtOrBelow(
                    threshold,
                    minimumHoursRemaining: preferences.autoResetWeeklyMinHoursRemaining,
                    expectedWindowEnd: windowEnd
                ),
                guardDate: windowEnd,
                detail: "Weekly quota was at \(weekly.percentLeft)% left, at or below your \(threshold)% setting, with more than \(preferences.autoResetWeeklyMinHoursRemaining)h before the natural weekly reset.",
                creditID: chosenCreditID
            )
        }
    }
    if !blockedTriggers.contains(.expiry),
       let minutes = preferences.autoResetMinutesBeforeExpiry,
       (1...60).contains(minutes),
       shouldRedeemExpiringReset(
           snapshot,
           minutesBeforeExpiry: minutes,
           lastRedeemedExpiry: lastRedeemedExpiry,
           lastRedeemedGrantID: lastRedeemedGrantID,
           blockedCredits: blockedExpiryCredits,
           now: now
       ) {
        let (expiry, creditID, isFable): (Date, String?, Bool) = {
            if snapshot.provider == .claudeCode && !snapshot.resetCreditGroups.isEmpty,
               let best = bestExpiringResetGroup(
                   in: snapshot,
                   minutesBeforeExpiry: minutes,
                   lastRedeemedExpiry: lastRedeemedExpiry,
                   lastRedeemedGrantID: lastRedeemedGrantID,
                   blockedCredits: blockedExpiryCredits,
                   now: now
               ),
               let exp = best.expiry {
                return (exp, best.grantID, best.kind == .fable)
            }
            if snapshot.provider == .codex,
               let best = bestExpiringCodexGrant(
                   in: snapshot,
                   minutesBeforeExpiry: minutes,
                   lastRedeemedExpiry: lastRedeemedExpiry,
                   lastRedeemedGrantID: lastRedeemedGrantID,
                   blockedCredits: blockedExpiryCredits,
                   now: now
               ),
               let exp = best.expiry {
                return (exp, best.redemptionID, false)
            }
            return (snapshot.resetCreditExpiry ?? now, snapshot.resetCreditGroups.first?.grantID, false)
        }()
        guard expiry > now else { return nil }
        let creditDesc = isFable ? "A banked Fable reset" : "A banked reset"
        return AutoRedeemClaim(
            trigger: .expiry,
            condition: .expiringBy(now.addingTimeInterval(TimeInterval(minutes * 60))),
            guardDate: expiry,
            detail: "\(creditDesc) was about to expire (in \(resetDescription(for: expiry))), within your \(minutes)-minute setting.",
            creditID: creditID
        )
    }
    return nil
}

func autoRedeemRetryAfter(for claim: AutoRedeemClaim, now: Date) -> Date {
    let regularRetry = now.addingTimeInterval(10 * 60)
    switch claim.trigger {
    case .weekly:
        return regularRetry
    case .expiry:
        let minuteBeforeExpiry = min(regularRetry, claim.guardDate.addingTimeInterval(-60))
        if minuteBeforeExpiry >= now.addingTimeInterval(60) {
            return minuteBeforeExpiry
        }
        // Too close for a minute's spacing: halve the time left so the retry still lands before expiry.
        return now.addingTimeInterval(max(5, claim.guardDate.timeIntervalSince(now) / 2))
    }
}

// A released weekly claim is blocked too: its cached snapshot still qualifies, and would win again over a due expiry retry.
func autoRedeemRetries(
    afterReleasing claim: AutoRedeemClaim,
    expiryRuleMatches: Bool,
    retrySoon: Bool = false,
    now: Date
) -> [AutoRedeemClaim.Trigger: Date] {
    let regularRetry = autoRedeemRetryAfter(for: claim, now: now)
    let retryAt = retrySoon ? min(regularRetry, now.addingTimeInterval(15)) : regularRetry
    var retries: [AutoRedeemClaim.Trigger: Date] = [:]
    switch claim.trigger {
    case .weekly:
        retries[.weekly] = retryAt
        if expiryRuleMatches {
            // Not yet tried, so it runs as soon as the account's in-flight redeem has finished.
            retries[.expiry] = now.addingTimeInterval(1)
        }
    case .expiry:
        retries[.expiry] = retryAt
    }
    return retries
}

func resetOutcomeSpentNothing(_ outcome: String) -> Bool {
    ["nothingToReset", "noCredit", "not_limited", "cooldown", "ineligible", "unavailable"].contains(outcome)
}

enum AutoRedeemGuardUpdate: Equatable {
    case keep
    case move(to: Date)
    case release
}

func autoRedeemGuardUpdate(for claim: AutoRedeemClaim, redeemed: RedeemedReset) -> AutoRedeemGuardUpdate {
    if resetOutcomeSpentNothing(redeemed.outcome) {
        return .release
    }
    guard claim.trigger == .expiry,
          let spent = redeemed.creditExpiry,
          abs(spent.timeIntervalSince(claim.guardDate)) >= 1 else {
        return .keep
    }
    return .move(to: spent)
}

func autoResetMarkerRatio(for window: RateLimitWindow, in snapshot: AccountSnapshot, preferences: AppPreferences) -> Double? {
    guard preferences.autoResetEnabled,
          let threshold = preferences.autoResetWeeklyPercentLeft,
          (0...99).contains(threshold),
          (1...168).contains(preferences.autoResetWeeklyMinHoursRemaining),
          canAutoRedeemReset(snapshot.provider),
          window.id == weeklyQuotaWindow(for: snapshot)?.id else {
        return nil
    }
    return Double(100 - threshold) / 100
}

func menuBarEntry(for snapshot: AccountSnapshot, preferredWindow: String? = nil) -> MenuBarStatusEntry {
    if let window = displayQuotaWindow(for: snapshot, preferredWindow: preferredWindow) {
        return MenuBarStatusEntry(
            provider: snapshot.provider,
            value: "\(window.percentLeft)%",
            windowLabel: window.label,
            accountLabel: snapshot.name
        )
    }
    let value = snapshot.remainingRatio.map(percentText) ?? snapshot.menuBarValue ?? "--"
    return MenuBarStatusEntry(provider: snapshot.provider, value: value, accountLabel: snapshot.name)
}

func smartRecommendation(for snapshots: [AccountSnapshot]) -> SmartRecommendation {
    let usable = snapshots.filter { !$0.isError && $0.remainingRatio != nil }
    guard let best = usable.max(by: { ($0.remainingRatio ?? 0) < ($1.remainingRatio ?? 0) }) else {
        return SmartRecommendation(
            title: "Connect an account",
            detail: "Toki needs at least one live usage source before it can recommend where to work.",
            accountID: nil,
            switchTarget: nil,
            switchCommand: nil,
            severity: .neutral
        )
    }

    if allTrackedQuotaExhausted(snapshots) {
        let suggestion = currentBreakSuggestion()
        return SmartRecommendation(
            title: suggestion.title,
            detail: "All tracked coding quota is empty. \(suggestion.detail)",
            accountID: nil,
            switchTarget: nil,
            switchCommand: nil,
            severity: .critical
        )
    }

    let ratio = best.remainingRatio ?? 0
    if ratio <= 0.15 {
        return SmartRecommendation(
            title: "All coding fuel is low",
            detail: "Best available is \(best.name) at \(percentText(ratio)). Consider waiting for the next reset.",
            accountID: best.id,
            switchTarget: best.switchTarget,
            switchCommand: best.switchCommand,
            severity: .critical
        )
    }

    if let activeClaude = usable.first(where: { $0.provider == .claudeCode && $0.switchTarget == nil }),
       let bestClaude = usable.filter({ $0.provider == .claudeCode }).max(by: { ($0.remainingRatio ?? 0) < ($1.remainingRatio ?? 0) }),
       bestClaude.id != activeClaude.id,
       (bestClaude.remainingRatio ?? 0) - (activeClaude.remainingRatio ?? 0) >= 0.20 {
        return SmartRecommendation(
            title: "Switch to \(bestClaude.name)",
            detail: "\(bestClaude.name) has \(percentText(bestClaude.remainingRatio ?? 0)) left versus \(percentText(activeClaude.remainingRatio ?? 0)) on the active Claude Code account.",
            accountID: bestClaude.id,
            switchTarget: bestClaude.switchTarget,
            switchCommand: bestClaude.switchCommand,
            severity: .warning
        )
    }

    let severity: RecommendationSeverity = ratio <= 0.35 ? .warning : .good
    return SmartRecommendation(
        title: "Use \(best.name) now",
        detail: "\(best.name) has the healthiest available quota at \(percentText(ratio)) remaining.",
        accountID: best.id,
        switchTarget: best.switchTarget,
        switchCommand: best.switchCommand,
        severity: severity
    )
}

func percentText(_ ratio: Double) -> String {
    "\(Int((max(0, min(1, ratio)) * 100).rounded()))%"
}

func allTrackedQuotaExhausted(_ snapshots: [AccountSnapshot]) -> Bool {
    let tracked = snapshots.filter { !$0.isError && $0.remainingRatio != nil }
    guard !tracked.isEmpty else { return false }
    return tracked.allSatisfy { ($0.remainingRatio ?? 1) <= 0.01 }
}

struct AccountGroup: Identifiable {
    var provider: Provider
    var snapshots: [AccountSnapshot]

    var id: Provider { provider }
}

/// Groups snapshots by provider, preserving each provider's position from its first account.
/// The accounts list draws each provider once, collapsing several accounts into one card, so
/// this keeps the provider's place in the list while collecting its siblings beside it.
func accountGroups(for snapshots: [AccountSnapshot]) -> [AccountGroup] {
    snapshots.reduce(into: []) { groups, snapshot in
        if let index = groups.firstIndex(where: { $0.provider == snapshot.provider }) {
            groups[index].snapshots.append(snapshot)
        } else {
            groups.append(AccountGroup(provider: snapshot.provider, snapshots: [snapshot]))
        }
    }
}

/// Splits the accounts list into the cards shown inline and the ones folded under the
/// Hidden chevron, preserving the incoming order in both halves so a card keeps its place
/// relative to its neighbours whichever side it is on. Hidden ids with no matching snapshot
/// (the account was removed, or has not loaded yet) simply match nothing.
func partitionHiddenAccounts(
    _ snapshots: [AccountSnapshot],
    hiddenAccountIDs: [String]
) -> (visible: [AccountSnapshot], hidden: [AccountSnapshot]) {
    guard !hiddenAccountIDs.isEmpty else { return (snapshots, []) }
    let hiddenIDs = Set(hiddenAccountIDs)
    var visible: [AccountSnapshot] = []
    var hidden: [AccountSnapshot] = []
    for snapshot in snapshots {
        if hiddenIDs.contains(snapshot.id) {
            hidden.append(snapshot)
        } else {
            visible.append(snapshot)
        }
    }
    return (visible, hidden)
}

struct BreakSuggestion {
    var title: String
    var detail: String
    var menuBarText: String
    var emoji: String
}

func currentBreakSuggestion(now: Date = Date()) -> BreakSuggestion {
    breakSuggestions[breakSuggestionIndex(for: now)]
}

private func breakSuggestionIndex(for date: Date) -> Int {
    let hour = Calendar.current.component(.hour, from: date)
    let day = Calendar.current.ordinality(of: .day, in: .year, for: date) ?? 0
    return abs(day + hour) % breakSuggestions.count
}

private let breakSuggestions = [
    BreakSuggestion(title: "Take a walk", detail: "Take a walk, mate. Ten minutes away from the screen is a valid productivity tool.", menuBarText: "Take a walk, mate", emoji: "🚶"),
    BreakSuggestion(title: "Drink water", detail: "Drink some water and let the next idea arrive without a loading spinner.", menuBarText: "Drink water", emoji: "💧"),
    BreakSuggestion(title: "Stretch a bit", detail: "Stand up, stretch your shoulders, and give your neck a tiny ceasefire.", menuBarText: "Stretch a bit", emoji: "🙆"),
    BreakSuggestion(title: "Make tea", detail: "Make tea or coffee and come back when the quota gods are less dramatic.", menuBarText: "Make tea", emoji: "☕️"),
    BreakSuggestion(title: "Look outside", detail: "Look out a window for a minute. The pixels will still be here.", menuBarText: "Look outside", emoji: "🌤️"),
    BreakSuggestion(title: "Tidy desk", detail: "Clear one small thing from your desk. Future you gets a cleaner runway.", menuBarText: "Tidy desk", emoji: "🧹"),
    BreakSuggestion(title: "Breathe slowly", detail: "Take five slow breaths. Debugging is better when your nervous system is not on fire.", menuBarText: "Breathe slowly", emoji: "🫁"),
    BreakSuggestion(title: "Rest your eyes", detail: "Rest your eyes for 60 seconds and let the afterimage of the code fade.", menuBarText: "Rest eyes", emoji: "😌"),
    BreakSuggestion(title: "Write a note", detail: "Write down the next thing you wanted to ask. Save the thought before the quota resets.", menuBarText: "Write a note", emoji: "📝"),
    BreakSuggestion(title: "Check posture", detail: "Reset your posture, unclench your jaw, and pretend ergonomics is a feature.", menuBarText: "Check posture", emoji: "🪑")
]

func svgPath(_ raw: String, in rect: CGRect, viewBox: CGSize) -> Path {
    let tokens = raw.replacingOccurrences(of: "Z", with: " Z ")
        .replacingOccurrences(of: "M", with: " M ")
        .replacingOccurrences(of: "L", with: " L ")
        .replacingOccurrences(of: "H", with: " H ")
        .replacingOccurrences(of: "V", with: " V ")
        .replacingOccurrences(of: "C", with: " C ")
        .split { $0.isWhitespace || $0 == "," }
        .map(String.init)

    var path = Path()
    var index = 0
    var command = ""
    var current = CGPoint.zero
    let scale = min(rect.width / viewBox.width, rect.height / viewBox.height)
    let xOffset = rect.midX - viewBox.width * scale / 2
    let yOffset = rect.midY - viewBox.height * scale / 2

    func mapped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: xOffset + point.x * scale, y: yOffset + point.y * scale)
    }

    func nextNumber() -> CGFloat? {
        guard index < tokens.count, let number = Double(tokens[index]) else { return nil }
        index += 1
        return CGFloat(number)
    }

    while index < tokens.count {
        if Double(tokens[index]) == nil {
            command = tokens[index]
            index += 1
        }

        switch command {
        case "M":
            guard let x = nextNumber(), let y = nextNumber() else { return path }
            current = CGPoint(x: x, y: y)
            path.move(to: mapped(current))
            command = "L"
        case "L":
            guard let x = nextNumber(), let y = nextNumber() else { return path }
            current = CGPoint(x: x, y: y)
            path.addLine(to: mapped(current))
        case "H":
            guard let x = nextNumber() else { return path }
            current = CGPoint(x: x, y: current.y)
            path.addLine(to: mapped(current))
        case "V":
            guard let y = nextNumber() else { return path }
            current = CGPoint(x: current.x, y: y)
            path.addLine(to: mapped(current))
        case "C":
            guard let x1 = nextNumber(), let y1 = nextNumber(),
                  let x2 = nextNumber(), let y2 = nextNumber(),
                  let x = nextNumber(), let y = nextNumber() else { return path }
            let end = CGPoint(x: x, y: y)
            path.addCurve(to: mapped(end), control1: mapped(CGPoint(x: x1, y: y1)), control2: mapped(CGPoint(x: x2, y: y2)))
            current = end
        case "Z":
            path.closeSubpath()
        default:
            index += 1
        }
    }

    return path
}
