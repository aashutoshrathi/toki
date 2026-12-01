import Foundation

struct ClaudeCodeAccountRecord: Hashable {
    var id: String
    var name: String
    var email: String?
    var organizationName: String?
    var organizationUUID: String?
    var accountNumber: Int?
    var isActive: Bool
    var source: String
    var credentials: String?
    var loadError: String?
    var label: AccountPresentation?
    /// True when this row came from the claude-swap registry. Its token is stored separately
    /// from the live sign-in, so usage must verify the profile still names the recorded account.
    var isSwapRecord: Bool = false

    // The human-facing label for this account.
    //
    // `name` carries whatever the registry recorded, which for claude-swap is the bare
    // email, while `id` is a machine key ("claude-1-user@example.com") built from the
    // registry's own account numbering. Neither reads as a name. An explicit nickname
    // always wins; otherwise "Claude - <email>" keeps a multi-account setup
    // distinguishable without leaking the internal numbering into the UI.
    //
    // `id` is deliberately left alone - it keys aliases, adjustments, and cached state,
    // so renaming it would orphan any of those a user has already set.
    var displayName: String {
        if let nickname = label?.nickname, !nickname.isEmpty { return nickname }
        guard let email, !email.isEmpty else { return "Claude" }
        return "Claude - \(email)"
    }
}

struct AccountPresentation: Hashable {
    var nickname: String?
    var emoji: String?
    var color: String?
}

struct ClaudeSwapSequence: Decodable {
    var activeAccountNumber: Int?
    var sequence: [Int]?
    var accounts: [String: ClaudeSwapAccount]
}

struct ClaudeSwapAccount: Decodable {
    var email: String
    var uuid: String?
    var organizationUuid: String?
    var organizationName: String?
    var added: String?
}

struct UsageMetric {
    var label: String
    var utilization: Double
    var resetDescription: String?
}

struct ClaudeCodeUsage {
    var primaryMetric: UsageMetric?
    var metrics: [MetricLine] = []
    var rateLimitWindows: [RateLimitWindow] = []
    /// Weekly limits that apply to one model rather than to everything. Kept apart from
    /// `rateLimitWindows` because they are a separate allowance: burning the Fable week does not
    /// touch the shared one, so folding them together would misreport both.
    var modelWindows: [RateLimitWindow] = []
    var worstUtilization: Double?
    var resetCreditsAvailable: Int = 0
    var resetCreditExpiry: Date?
    var resetGrantID: String?
    var resetCreditGroups: [ResetCreditGroup] = []
    var resetCreditGrants: [ResetGrantItem] = []

    var hasUsage: Bool {
        !metrics.isEmpty
    }

    init(json: Any) {
        guard let data = json as? [String: Any] else { return }

        if let fiveHour = data["five_hour"] as? [String: Any] {
            appendWindow("5h", fiveHour, duration: 5 * 3600)
        }
        if let sevenDay = data["seven_day"] as? [String: Any] {
            appendWindow("7d", sevenDay, duration: 7 * 86_400)
        }
        if let extraUsage = data["extra_usage"] as? [String: Any] {
            appendExtraUsage(extraUsage)
        }
        appendModelWindows(data["limits"])
        applyResetGrants(data["cedar_ember"])
    }

    private mutating func applyResetGrants(_ raw: Any?) {
        guard let block = raw as? [String: Any], block["eligible"] as? Bool == true else { return }
        let atLimit = block["at_limit"] as? Bool ?? false
        let grants = (block["grants"] as? [[String: Any]]) ?? []
        let nextGrantID = block["next_grant_id"] as? String

        let activeGrants = grants.filter { grant in
            guard let left = optionalNumber(grant["resets_left"]), left > 0,
                  grant["paused"] as? Bool != true,
                  grant["usable_now"] as? Bool == true else { return false }
            return true
        }

        // Anthropic only accepts the named next grant; if nextGrantID is absent or not among active grants,
        // no reset can be redeemed right now.
        guard let nextGrantID, activeGrants.contains(where: { $0["id"] as? String == nextGrantID }) else {
            resetCreditsAvailable = 0
            resetCreditExpiry = nil
            resetGrantID = nil
            resetCreditGroups = []
            resetCreditGrants = []
            return
        }

        let usable = activeGrants.filter { grant in
            return atLimit || grant["use_requires_limit"] as? Bool != true
        }
        let nextCanRedeem = usable.contains(where: { $0["id"] as? String == nextGrantID })

        var groups: [ResetCreditGroup] = []
        let standardGrants = grants.filter { !Self.isFableGrant($0) }
        let fableGrants = grants.filter { Self.isFableGrant($0) }

        func processGroup(kind: ResetCreditGroup.Kind, candidateGrants: [[String: Any]]) -> ResetCreditGroup? {
            let activeCandidates = candidateGrants.filter { grant in
                guard let left = optionalNumber(grant["resets_left"]), left > 0,
                      grant["paused"] as? Bool != true,
                      grant["usable_now"] as? Bool == true else { return false }
                return true
            }
            guard !activeCandidates.isEmpty else { return nil }

            let totalLeft = activeCandidates.reduce(0) { $0 + Int(optionalNumber($1["resets_left"]) ?? 0) }
            guard totalLeft > 0 else { return nil }

            let nextGrant = activeCandidates.first(where: { $0["id"] as? String == nextGrantID })
            let isNextInThisGroup = nextGrant != nil
            let groupGrantID = isNextInThisGroup ? nextGrantID : nil
            let chosenGrant = nextGrant ?? activeCandidates[0]
            let requiresLimit = chosenGrant["use_requires_limit"] as? Bool ?? false
            // For the active group, use the next grant's expiry; for queued groups, use the soonest expiry
            let expiry = isNextInThisGroup
                ? resetDate(chosenGrant["ends_at"])
                : activeCandidates.compactMap { resetDate($0["ends_at"]) }.min()
            let label = chosenGrant["label"] as? String
            let clears = (chosenGrant["clears"] as? [String]) ?? []

            return ResetCreditGroup(
                kind: kind,
                count: totalLeft,
                expiry: expiry,
                grantID: groupGrantID,
                label: label,
                requiresLimit: requiresLimit,
                atLimit: atLimit,
                clears: clears
            )
        }

        if let std = processGroup(kind: .standard, candidateGrants: standardGrants) {
            groups.append(std)
        }
        if let fab = processGroup(kind: .fable, candidateGrants: fableGrants) {
            groups.append(fab)
        }

        resetCreditGroups = groups

        var grantItems: [ResetGrantItem] = []
        for grant in activeGrants {
            guard let id = grant["id"] as? String else { continue }
            let count = Int(optionalNumber(grant["resets_left"]) ?? 1)
            let isFable = Self.isFableGrant(grant)
            let kind: ResetCreditGroup.Kind = isFable ? .fable : .standard
            let expiry = resetDate(grant["ends_at"])
            let label = grant["label"] as? String
            let clears = (grant["clears"] as? [String]) ?? []
            let reqLimit = grant["use_requires_limit"] as? Bool ?? false
            let isNext = (id == nextGrantID)
            grantItems.append(
                ResetGrantItem(
                    id: id,
                    label: label,
                    kind: kind,
                    count: count,
                    expiry: expiry,
                    requiresLimit: reqLimit,
                    atLimit: atLimit,
                    clears: clears,
                    isNext: isNext
                )
            )
        }
        let nextItems = grantItems.filter(\.isNext)
        let otherItems = grantItems.filter { !$0.isNext }
        resetCreditGrants = nextItems + otherItems

        let nextGrant = activeGrants.first(where: { $0["id"] as? String == nextGrantID })
        resetCreditsAvailable = usable.reduce(0) { $0 + Int(optionalNumber($1["resets_left"]) ?? 0) }
        resetCreditExpiry = nextGrant.flatMap { resetDate($0["ends_at"]) }
        resetGrantID = nextCanRedeem ? nextGrantID : nil

        for group in groups {
            var value = "\(group.count) available"
            if group.grantID == nil {
                value += " · queued"
            }
            if group.requiresLimit && !atLimit {
                value += " · requires limit"
            }
            if let exp = group.expiry {
                value += " · expires \(resetDescription(for: exp))"
            }
            let label = groups.count > 1
                ? "Resets (\(group.kind.displayName))"
                : (group.kind == .fable ? "Resets (Fable)" : "Resets")
            metrics.append(MetricLine(label: label, value: value))
        }
    }

    static func isFableGrant(_ grant: [String: Any]) -> Bool {
        let clears = (grant["clears"] as? [String]) ?? []
        let id = (grant["id"] as? String ?? "").lowercased()
        let label = (grant["label"] as? String ?? "").lowercased()
        if clears.contains(where: { $0.lowercased().contains("fable") }) {
            return true
        }
        return id.contains("fable") || label.contains("fable")
    }

    // The top-level keys are codenames (seven_day_omelette, seven_day_tangelo) that say nothing
    // about which model they belong to, and a release can add another at any time. `limits`
    // describes itself instead: a scoped weekly entry carries the model's own display name, so a
    // limit for a model Toki has never heard of renders correctly and reads the way Anthropic
    // writes it.
    private mutating func appendModelWindows(_ raw: Any?) {
        guard let entries = raw as? [[String: Any]] else { return }
        for entry in entries {
            guard Self.isScopedWeekly(entry),
                  let name = Self.scopeName(entry["scope"]),
                  let percentUsed = optionalNumber(entry["percent"]) else { continue }

            let clampedUsed = max(0, min(100, percentUsed))
            let reset = resetDescription(entry["resets_at"])
            let label = "\(name) 7d"
            modelWindows.append(RateLimitWindow(
                label: label,
                percentLeft: Int((100 - clampedUsed).rounded()),
                resetHint: reset.map { "resets in \($0)" },
                resetAt: resetDate(entry["resets_at"]),
                duration: 7 * 86_400
            ))

            // Written the same way the 5h and 7d lines are, so the detail list reads as one set
            // rather than as a stray row in its own format.
            var value = "\(Int(clampedUsed.rounded()))% used"
            if let reset {
                value += " - resets in \(reset)"
            }
            metrics.append(MetricLine(label: label, value: value))
        }
    }

    /// `weekly_scoped` is what the API calls a limit that applies to one model. `weekly_all` is
    /// the shared allowance, already covered by seven_day, and counting it here would show the
    /// same quota twice. The group check is a fallback for a kind spelled differently later.
    static func isScopedWeekly(_ entry: [String: Any]) -> Bool {
        let kind = (entry["kind"] as? String) ?? ""
        if kind == "weekly_all" { return false }
        return kind == "weekly_scoped" || kind.hasPrefix("weekly") || (entry["group"] as? String) == "weekly"
    }

    /// The scope is an object - `scope.model.display_name` - not a string, so a model reads as
    /// "Fable 5" rather than as whatever codename the top-level keys use. A bare string is
    /// accepted too, in case the shape is ever flattened.
    static func scopeName(_ scope: Any?) -> String? {
        if let text = scope as? String, !text.isEmpty { return text }
        guard let dict = scope as? [String: Any] else { return nil }
        if let model = dict["model"] as? [String: Any],
           let name = model["display_name"] as? String, !name.isEmpty { return name }
        if let name = dict["display_name"] as? String, !name.isEmpty { return name }
        return nil
    }

    private mutating func appendWindow(_ label: String, _ window: [String: Any], duration: TimeInterval) {
        // Anthropic keeps a window key in the response even when that quota does not apply,
        // using null utilization. Treat that as absent rather than inventing 0% usage.
        guard let utilization = optionalNumber(window["utilization"]) else { return }

        worstUtilization = max(worstUtilization ?? utilization, utilization)
        let reset = resetDescription(window["resets_at"])
        let metric = UsageMetric(
            label: label,
            utilization: utilization,
            resetDescription: reset
        )
        if primaryMetric == nil {
            primaryMetric = metric
        }

        let clampedUsed = max(0, min(100, utilization))
        rateLimitWindows.append(RateLimitWindow(
            label: label,
            percentLeft: Int((100 - clampedUsed).rounded()),
            resetHint: reset.map { "resets in \($0)" },
            resetAt: resetDate(window["resets_at"]),
            duration: duration
        ))

        var value = "\(Int(clampedUsed.rounded()))% used"
        if let reset {
            value += " - resets in \(reset)"
        }
        metrics.append(MetricLine(label: label, value: value))
    }

    private mutating func appendExtraUsage(_ extraUsage: [String: Any]) {
        guard (extraUsage["is_enabled"] as? Bool) == true else {
            metrics.append(MetricLine(label: "Extra", value: "Disabled"))
            return
        }

        guard let usedCents = optionalNumber(extraUsage["used_credits"]),
              let limitCents = optionalNumber(extraUsage["monthly_limit"]),
              let utilization = optionalNumber(extraUsage["utilization"]) else {
            metrics.append(MetricLine(label: "Extra", value: "Enabled"))
            return
        }
        var value = "\(formatUSD(usedCents / 100)) / \(formatUSD(limitCents / 100))"
        value += " - \(Int(utilization.rounded()))%"
        if let reset = resetDescription(extraUsage["resets_at"]) {
            value += " - resets in \(reset)"
        }
        metrics.append(MetricLine(label: "Extra", value: value))
    }
}

struct DebugLogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let message: String
}

struct MenuBarStatusEntry: Identifiable, Codable, Sendable {
    var id: Provider { provider }
    var provider: Provider
    var value: String
    var leadingText: String? = nil
    var windowLabel: String? = nil
    /// The account this segment stands for. One segment per provider can't show two Codex
    /// homes at once, so the name is what tells the reader whose quota the number is.
    var accountLabel: String? = nil
}
