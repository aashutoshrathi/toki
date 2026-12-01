import Foundation

struct CodexAppServerPayload {
    var usage: Any?
    var rateLimits: Any?
    var account: Any?
    var binarySource: CodexBinary?
}

struct CodexUsage {
    var metrics: [MetricLine] = []
    var todayTokens: Double?
    private var summary: [String: Any] = [:]

    var hasUsage: Bool {
        !metrics.isEmpty || todayTokens != nil
    }

    init(json: Any) {
        guard let data = json as? [String: Any] else { return }
        summary = (data["summary"] as? [String: Any]) ?? [:]

        let buckets = dailyBuckets(in: data)
        if let todayBucket = bucketForToday(buckets) {
            todayTokens = optionalNumber(firstValue(todayBucket, keys: ["tokens"]))
        }

        if let todayTokens {
            metrics.append(MetricLine(label: "Today", value: "\(formatCompact(todayTokens)) tokens"))
        } else if let bucket = latestBucket(buckets),
                  let tokens = optionalNumber(firstValue(bucket, keys: ["tokens"])),
                  let day = firstValue(bucket, keys: ["start_date", "startDate"]) as? String {
            metrics.append(MetricLine(label: "Latest day", value: "\(formatCompact(tokens)) tokens · \(day.prefix(10))"))
        }
        if let lifetime = summaryMetric("lifetime_tokens", "lifetimeTokens") {
            metrics.append(MetricLine(label: "Lifetime", value: "\(formatCompact(lifetime)) tokens"))
        }
        if let peak = summaryMetric("peak_daily_tokens", "peakDailyTokens") {
            metrics.append(MetricLine(label: "Peak day", value: "\(formatCompact(peak)) tokens"))
        }
        if let longestTurn = summaryMetric("longest_running_turn_sec", "longestRunningTurnSec"),
           longestTurn > 0 {
            metrics.append(MetricLine(label: "Longest turn", value: formatDuration(seconds: longestTurn)))
        }
        if let currentStreak = summaryMetric("current_streak_days", "currentStreakDays") {
            metrics.append(MetricLine(label: "Current streak", value: "\(Int(currentStreak)) days"))
        }
        if let longestStreak = summaryMetric("longest_streak_days", "longestStreakDays") {
            metrics.append(MetricLine(label: "Longest streak", value: "\(Int(longestStreak)) days"))
        }
    }

    func summaryMetric(_ keys: String...) -> Double? {
        optionalNumber(firstValue(summary, keys: keys))
    }

    private func dailyBuckets(in data: [String: Any]) -> [[String: Any]] {
        for key in ["daily_usage_buckets", "dailyUsageBuckets"] {
            if let buckets = data[key] as? [[String: Any]] {
                return buckets
            }
        }
        return []
    }

    private func bucketForToday(_ buckets: [[String: Any]]) -> [String: Any]? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())
        return buckets.first { bucket in
            guard let startDate = firstValue(bucket, keys: ["start_date", "startDate"]) as? String else {
                return false
            }
            return startDate.hasPrefix(today)
        }
    }

    private func latestBucket(_ buckets: [[String: Any]]) -> [String: Any]? {
        buckets.max { lhs, rhs in
            let lhsDate = (firstValue(lhs, keys: ["start_date", "startDate"]) as? String) ?? ""
            let rhsDate = (firstValue(rhs, keys: ["start_date", "startDate"]) as? String) ?? ""
            return lhsDate < rhsDate
        }
    }
}

struct CodexRateLimits {
    var metrics: [MetricLine] = []
    var primary: String?
    var subtitle: String?
    var remainingRatio: Double?
    var progressRatio: Double?
    var resetCreditsAvailable: Int = 0
    // The soonest expiry among available reset credits. Null when credits don't expire or when
    // only availableCount is known (the credits detail array is absent). Surfaced so the user
    // can decide whether to redeem now or wait — see issue #130.
    var resetCreditExpiry: Date?
    // Redeemed first, as the Codex TUI does, so a credit about to lapse is not left to expire.
    var soonestExpiringCreditID: String?
    var resetCreditGrants: [ResetGrantItem] = []
    var hasCreditDetails = false
    var primaryWindow: RateLimitWindow?
    var secondaryWindow: RateLimitWindow?
    // The soonest reset across all windows, tracked as a unix timestamp so the earliest wins
    // even when the weekly window rolls over before the 5-hour one.
    private var earliestResetAt: Double?
    private var earliestResetText: String?

    var hasUsage: Bool {
        !metrics.isEmpty || primary != nil
    }

    init(json: Any) {
        guard let data = json as? [String: Any] else { return }
        let limits = preferredLimit(from: data)
        let plan = firstValue(limits, keys: ["planType"]) as? String
        subtitle = plan.map { "OpenAI Codex - \($0)" } ?? "OpenAI Codex rate limits"

        if let primaryData = limits["primary"] as? [String: Any] {
            appendWindow(primaryData, slot: .primary)
        }
        if let secondaryData = limits["secondary"] as? [String: Any] {
            appendWindow(secondaryData, slot: .secondary)
        }
        // The headline uses the provider's primary slot. The two window rows follow duration order.
        if primaryWindow?.label == "7d", secondaryWindow?.label == "5h" {
            (primaryWindow, secondaryWindow) = (secondaryWindow, primaryWindow)
            metrics.swapAt(0, 1)
        }
        // Surface the soonest window reset in the subtitle too, so the expanded card's header
        // states when quota returns without having to read it off a metric row.
        if let reset = earliestResetText, let base = subtitle {
            subtitle = "\(base) · \(reset.prefix(1).uppercased() + reset.dropFirst())"
        }
        if let resetCredits = data["rateLimitResetCredits"] as? [String: Any] {
            let reportedCount = optionalNumber(firstValue(resetCredits, keys: ["availableCount"]))
            let available = creditGrants(in: resetCredits)
            hasCreditDetails = resetCredits["credits"] is [[String: Any]]
            let targetCount = reportedCount.map { Self.saneCount($0) } ?? available.count
            resetCreditGrants = Array(available.prefix(targetCount))
            if resetCreditGrants.count < targetCount {
                let missing = targetCount - resetCreditGrants.count
                var usedIDs = Set(resetCreditGrants.map(\.id))
                var nextID = resetCreditGrants.count + 1
                for _ in 0..<missing {
                    while usedIDs.contains("codex-synthetic-reset-\(nextID)") { nextID += 1 }
                    resetCreditGrants.append(ResetGrantItem(
                        id: "codex-synthetic-reset-\(nextID)",
                        label: "Rate Limit Reset",
                        kind: .standard,
                        count: 1,
                        expiry: nil,
                        clears: ["five_hour", "seven_day"],
                        isNext: false
                    ))
                    usedIDs.insert("codex-synthetic-reset-\(nextID)")
                    nextID += 1
                }
            }
            if !resetCreditGrants.isEmpty {
                resetCreditGrants[0].isNext = true
            }
            resetCreditsAvailable = targetCount
            resetCreditExpiry = resetCreditGrants.compactMap(\.expiry).first
            soonestExpiringCreditID = resetCreditGrants.first(where: { $0.expiry != nil })?.redemptionID
            if resetCreditsAvailable > 0 {
                var value = "\(resetCreditsAvailable) available"
                if let expiry = resetCreditExpiry {
                    value += " · expires \(resetDescription(for: expiry))"
                }
                metrics.append(MetricLine(label: "Resets", value: value))
            }
        }
        if let credits = limits["credits"] as? [String: Any] {
            appendCredits(credits)
        }
        if let reached = firstValue(limits, keys: ["rateLimitReachedType"]) as? String, !reached.isEmpty {
            metrics.append(MetricLine(label: "Limit", value: reached))
        }
    }

    private func preferredLimit(from data: [String: Any]) -> [String: Any] {
        if let byID = data["rateLimitsByLimitId"] as? [String: Any],
           let codex = byID["codex"] as? [String: Any] {
            return codex
        }
        return (data["rateLimits"] as? [String: Any]) ?? [:]
    }

    private static func saneCount(_ value: Double) -> Int {
        guard value.isFinite, value >= 0 else { return 0 }
        return value >= 10_000 ? 10_000 : Int(value.rounded(.towardZero))
    }

    private func creditGrants(in resetCredits: [String: Any]) -> [ResetGrantItem] {
        guard let credits = resetCredits["credits"] as? [[String: Any]] else { return [] }
        var grants: [(item: ResetGrantItem, index: Int)] = []
        var usedIDs = Set(credits.compactMap { firstValue($0, keys: ["id", "creditId", "creditID"]) as? String })
        for (index, credit) in credits.enumerated() {
            if let status = credit["status"] as? String {
                let normalizedStatus = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if ["unavailable", "not_available", "redeemed", "expired", "consumed", "used"].contains(normalizedStatus) {
                    continue
                }
            }
            let realID = (firstValue(credit, keys: ["id", "creditId", "creditID"]) as? String)
                .flatMap { $0.isEmpty ? nil : $0 }
            var itemID = realID ?? "codex-synthetic-detail-\(index + 1)"
            if realID == nil {
                while usedIDs.contains(itemID) { itemID += "-missing" }
                usedIDs.insert(itemID)
            }
            let expiry: Date? = {
                if let value = optionalNumber(credit["expiresAt"]) {
                    guard value.isFinite else { return nil }
                    let normalized = value > 100_000_000_000 ? value / 1000 : value
                    guard normalized >= Date.distantPast.timeIntervalSince1970,
                          normalized <= Date.distantFuture.timeIntervalSince1970 else { return nil }
                    return Date(timeIntervalSince1970: normalized)
                }
                return resetDate(credit["expiresAt"])
            }()
            let item = ResetGrantItem(
                id: itemID,
                redemptionID: realID,
                label: (credit["title"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                kind: .standard,
                count: 1,
                expiry: expiry,
                clears: ["five_hour", "seven_day"]
            )
            grants.append((item, index))
        }
        let sorted = grants
            .sorted {
                switch ($0.item.expiry, $1.item.expiry) {
                case let (left?, right?):
                    if left != right { return left < right }
                    return $0.index < $1.index
                case (nil, nil): return $0.index < $1.index
                case (_?, nil): return true
                case (nil, _?): return false
                }
            }
        var seenIDs = Set<String>()
        return sorted.compactMap { grant in
            guard let redemptionID = grant.item.redemptionID else { return grant.item }
            return seenIDs.insert(redemptionID).inserted ? grant.item : nil
        }
    }

    private enum WindowSlot {
        case primary, secondary

        var fallbackLabel: String {
            switch self {
            case .primary: return "5h"
            case .secondary: return "7d"
            }
        }
    }

    private mutating func appendWindow(_ window: [String: Any], slot: WindowSlot) {
        guard let usedPercent = optionalNumber(firstValue(window, keys: ["usedPercent"])) else {
            return
        }

        let label = windowLabel(window, fallback: slot.fallbackLabel)
        let clampedUsed = max(0, min(100, usedPercent))
        let percentLeft = Int((100 - clampedUsed).rounded())
        let resetText = resetDescriptionFromUnix(firstValue(window, keys: ["resetsAt"])).map { "resets in \($0)" }

        // Track the soonest reset across every window for the subtitle, comparing the raw
        // timestamps rather than assuming the primary window rolls over first.
        if let resetsAt = optionalNumber(firstValue(window, keys: ["resetsAt"])), let resetText,
           resetsAt < (earliestResetAt ?? .greatestFiniteMagnitude) {
            earliestResetAt = resetsAt
            earliestResetText = resetText
        }

        if primary == nil {
            primary = "\(percentLeft)% left"
            progressRatio = clampedUsed / 100
            remainingRatio = 1 - (clampedUsed / 100)
        }

        let summary = RateLimitWindow(
            label: label, percentLeft: percentLeft, resetHint: resetText,
            resetAt: optionalNumber(window["resetsAt"]).map { Date(timeIntervalSince1970: $0) },
            duration: optionalNumber(window["windowDurationMins"]).map { $0 * 60 }
        )
        switch slot {
        case .primary: primaryWindow = summary
        case .secondary: secondaryWindow = summary
        }

        var value = "\(Int(clampedUsed.rounded()))% used"
        if let resetText { value += " - \(resetText)" }
        metrics.append(MetricLine(label: label, value: value))
    }

    private func windowLabel(_ window: [String: Any], fallback: String) -> String {
        guard let minutes = optionalNumber(firstValue(window, keys: ["windowDurationMins"])) else {
            return fallback
        }
        if minutes == 300 { return "5h" }
        if minutes == 10080 { return "7d" }
        if minutes >= 1440 { return "\(Int(minutes / 1440))d" }
        if minutes >= 60 { return "\(Int(minutes / 60))h" }
        return "\(Int(minutes))m"
    }

    private mutating func appendCredits(_ credits: [String: Any]) {
        if let unlimited = credits["unlimited"] as? Bool, unlimited {
            metrics.append(MetricLine(label: "Credits", value: "Unlimited"))
            return
        }
        if let hasCredits = credits["hasCredits"] as? Bool {
            metrics.append(MetricLine(label: "Credits", value: hasCredits ? "Available" : "Depleted"))
        }
        if let balance = credits["balance"] as? String, !balance.isEmpty {
            metrics.append(MetricLine(label: "Balance", value: balance))
        }
    }
}

struct CodexAccountInfo {
    static func isSignedIn(_ value: Any?) -> Bool {
        account(from: value) != nil
    }

    static func email(from value: Any?) -> String? {
        guard let email = firstValue(account(from: value) ?? [:], keys: ["email"]) as? String,
              !email.isEmpty else {
            return nil
        }
        return email
    }

    static func identity(from value: Any?) -> String? {
        guard let email = email(from: value)?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty else {
            return nil
        }
        let routing = (value as? [String: Any])?["workspaceRouting"] as? [String: Any]
        let workspace = (routing?["chatgptAccountId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return [email, workspace].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "|")
    }

    static func lines(from value: Any?) -> [MetricLine] {
        guard let account = account(from: value) else { return [] }

        var lines: [MetricLine] = []
        if let type = firstValue(account, keys: ["type"]) as? String {
            lines.append(MetricLine(label: "Account type", value: type))
        }
        if let plan = firstValue(account, keys: ["planType"]) as? String {
            lines.append(MetricLine(label: "Plan", value: plan))
        }
        if let email = firstValue(account, keys: ["email"]) as? String, !email.isEmpty {
            lines.append(MetricLine(label: "Email", value: email))
        }
        return lines
    }

    private static func account(from value: Any?) -> [String: Any]? {
        guard let data = value as? [String: Any] else { return nil }
        return data["account"] as? [String: Any]
    }
}
