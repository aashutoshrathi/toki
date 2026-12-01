import Foundation

struct MetricLine: Identifiable, Hashable {
    var id = UUID()
    var label: String
    var value: String
}

// A single rate-limit window (e.g. Codex's rolling 5h window or its 7-day window), broken
// out separately from `metrics` so providers with more than one concurrent quota window can
// surface each one explicitly instead of collapsing them into a single generic percentage.
struct RateLimitWindow: Identifiable, Hashable {
    var id: String { label }
    var label: String
    var percentLeft: Int
    var resetHint: String?
    var resetAt: Date? = nil
    var duration: TimeInterval? = nil

    func expectedRemainingRatio(at date: Date = Date()) -> Double? {
        guard let resetAt, let duration, duration.isFinite, duration > 0 else { return nil }
        let remaining = resetAt.timeIntervalSince(date)
        guard remaining > 0, remaining <= duration else { return nil }
        return remaining / duration
    }

    func paceDeviation(at date: Date = Date()) -> Int? {
        guard let expectedRemaining = expectedRemainingRatio(at: date) else { return nil }
        let expectedUsed = (1 - expectedRemaining) * 100
        return Int((Double(100 - percentLeft) - expectedUsed).rounded())
    }
}

struct ResetCreditGroup: Identifiable, Hashable, Sendable {
    enum Kind: String, Hashable, Codable, Sendable {
        case standard = "standard"
        case fable = "fable"

        var displayName: String {
            switch self {
            case .standard: return "Standard"
            case .fable: return "Fable"
            }
        }
    }

    var id: String { "\(kind.rawValue)-\(grantID ?? "")" }
    var kind: Kind
    var count: Int
    var expiry: Date? = nil
    var grantID: String? = nil
    var label: String? = nil
    var requiresLimit: Bool = false
    var atLimit: Bool = false
    var clears: [String] = []

    var canRedeemNow: Bool {
        if requiresLimit && !atLimit { return false }
        return count > 0 && grantID != nil
    }

    var requirementDescription: String? {
        if requiresLimit {
            return atLimit ? "At rate limit" : "Requires rate limit"
        }
        return nil
    }

    var unavailableReason: String? {
        guard !canRedeemNow else { return nil }
        if count <= 0 { return "No credits remaining" }
        var parts: [String] = []
        if grantID == nil {
            parts.append("queued behind active reset")
        }
        if requiresLimit && !atLimit {
            let target = kind == .fable ? "Fable 7d limit" : "rate limit"
            parts.append("requires reaching \(target) first")
        }
        return parts.isEmpty ? "cannot be redeemed right now" : parts.joined(separator: "; ")
    }
}

struct ResetGrantItem: Identifiable, Hashable, Sendable {
    var id: String
    var redemptionID: String? = nil
    var label: String?
    var kind: ResetCreditGroup.Kind
    var count: Int
    var expiry: Date? = nil
    var requiresLimit: Bool = false
    var atLimit: Bool = false
    var clears: [String] = []
    var isNext: Bool = false

    var title: String {
        if let label, !label.isEmpty {
            return label
        }
        return kind == .fable ? "Fable Reset" : "Standard Reset"
    }

    var clearsDescription: String {
        if clears.isEmpty { return "Standard window" }
        let has5h = clears.contains(where: { $0.lowercased().contains("five_hour") })
        let has7d = clears.contains(where: { $0.lowercased() == "seven_day" })
        let hasFable = clears.contains(where: { $0.lowercased().contains("fable") })
        if has5h && has7d { return "5h & 7d limits" }
        if hasFable { return "7d Fable limit" }
        if has7d { return "7d limit" }
        if has5h { return "5h limit" }
        return clears.joined(separator: ", ")
    }

    var statusDescription: String {
        if isNext {
            if requiresLimit && !atLimit {
                return "Requires rate limit"
            }
            return "Active (ready)"
        }
        if requiresLimit && !atLimit {
            let target = kind == .fable ? "Fable 7d limit" : "rate limit"
            return "Queued (needs \(target))"
        }
        return "Queued"
    }
}

struct WeeklySubscriptionQuota: Hashable {
    let email: String
    let ratio: Double
    let window: RateLimitWindow
}

struct AccountSnapshot: Identifiable, Hashable {
    var id: String
    var name: String
    var provider: Provider
    var codexIdentity: String? = nil
    /// For Codex, the resolved home directory this account signs in from (derived from
    /// `codexAuthPath`, default `~/.codex`). Matched against a running session's CODEX_HOME to
    /// attribute that session to this account; nil for every other provider.
    var codexHome: String? = nil
    var primary: String
    var subtitle: String
    var remainingRatio: Double?
    var progressRatio: Double? = nil
    var resetCreditsAvailable: Int = 0
    // Soonest expiry of available Codex reset credits. Null when credits don't expire or
    // when only the count is known. Surfaced in the UI so the user can decide whether to
    // redeem now or wait (issue #130).
    var resetCreditExpiry: Date? = nil
    var resetCreditGroups: [ResetCreditGroup] = []
    var resetCreditGrants: [ResetGrantItem] = []
    var metrics: [MetricLine]
    var accountInfo: [MetricLine] = []
    /// Full organization UUID for Claude Code accounts, used to keep same-email labels
    /// scoped to the right organization. The displayed "Org ID" line is shortened.
    var organizationUUID: String? = nil
    /// The config account that produced this row. A Claude Code config account can fan out
    /// into several claude-swap rows, so the row id alone cannot scope a rollback.
    var ownerAccountID: String? = nil
    /// True when a 429 fallback substituted a previous row instead of a live reading.
    var isCached: Bool = false
    var isError: Bool = false
    var canAdjust: Bool = false
    var switchTarget: String?
    var switchCommand: String?
    var emoji: String?
    var colorHex: String?
    var primaryWindow: RateLimitWindow? = nil
    var secondaryWindow: RateLimitWindow? = nil
    /// Weekly limits scoped to a single model, which are a separate allowance from the shared
    /// windows above rather than a subdivision of them.
    var modelWindows: [RateLimitWindow] = []
    /// Further plan-wide windows past `primaryWindow`/`secondaryWindow`. OpenCode Go reports
    /// three concurrent caps (5-hour, weekly, monthly) but only two of the named slots exist,
    /// so the third still needs somewhere to live to stay visible.
    var extraWindows: [RateLimitWindow] = []

    /// Plan-wide windows only: the named slots plus any extra plan caps. Model-scoped
    /// allowances are deliberately excluded - they are a separate allowance and never the
    /// number a menu bar should represent for the account.
    var planWindows: [RateLimitWindow] {
        [primaryWindow, secondaryWindow].compactMap { $0 } + extraWindows
    }

    /// Every window a provider reported, in the order it should be drawn.
    var allWindows: [RateLimitWindow] {
        planWindows + modelWindows
    }

    /// All available and queued reset grants for this account, with their queue and limit status.
    var allResetGrants: [ResetGrantItem] {
        if !resetCreditGrants.isEmpty {
            return resetCreditGrants
        }
        if !resetCreditGroups.isEmpty {
            return resetCreditGroups.map { group in
                ResetGrantItem(
                    id: group.grantID ?? group.id,
                    redemptionID: group.grantID,
                    label: group.label,
                    kind: group.kind,
                    count: group.count,
                    expiry: group.expiry,
                    requiresLimit: group.requiresLimit,
                    atLimit: group.atLimit,
                    clears: group.clears,
                    isNext: group.canRedeemNow
                )
            }
        }
        if provider == .codex, resetCreditsAvailable > 0 {
            return (0..<resetCreditsAvailable).map { index in
                ResetGrantItem(
                    id: index == 0 ? "codex-reset" : "codex-reset-\(index + 1)",
                    label: "Rate Limit Reset",
                    kind: .standard,
                    count: 1,
                    expiry: index == 0 ? resetCreditExpiry : nil,
                    requiresLimit: false,
                    atLimit: false,
                    clears: ["five_hour", "seven_day"],
                    isNext: index == 0
                )
            }
        }
        if resetCreditsAvailable > 0 {
            return [
                ResetGrantItem(
                    id: "codex-reset",
                    label: "Rate Limit Reset",
                    kind: .standard,
                    count: resetCreditsAvailable,
                    expiry: resetCreditExpiry,
                    requiresLimit: false,
                    atLimit: false,
                    clears: ["five_hour", "seven_day"],
                    isNext: true
                )
            ]
        }
        return []
    }
    // A compact value (e.g. Pi's "$1.20" today-spend) for cost-based providers that have no
    // percentage to show. When set, the menu bar renders this instead of a "--" placeholder.
    var menuBarValue: String? = nil
    // True when usage is unavailable - the card still
    // shows identity and active-session count, but never a percentage or progress bar.
    var isAgentDetectionOnly: Bool = false
    var isSignInExpired: Bool = false
    var lastActivity: Date? = nil
    var weeklySubscriptionQuota: WeeklySubscriptionQuota? = nil
    var sharedWithCursorID: String? = nil
    var cursorIdentity: String? = nil

    func sessionProviders(among snapshots: [AccountSnapshot]) -> Set<Provider> {
        if provider == .cursor, snapshots.contains(where: { $0.sharedWithCursorID == id }) {
            return [.cursor, .grok]
        }
        return [provider]
    }

    func sharedDisplayName(among snapshots: [AccountSnapshot]) -> String {
        sessionProviders(among: snapshots).count > 1 ? "\(name) & Grok" : name
    }

    static let loadingPrimary = "Refreshing"

    var isLoadingPlaceholder: Bool {
        primary == AccountSnapshot.loadingPrimary && metrics.isEmpty && remainingRatio == nil
    }

    static func loading(for account: AccountConfig) -> AccountSnapshot {
        AccountSnapshot(
            id: account.id,
            name: account.name,
            provider: account.provider,
            primary: loadingPrimary,
            subtitle: account.provider.displayName,
            remainingRatio: nil,
            progressRatio: nil,
            metrics: [],
            isError: false
        )
    }
}
