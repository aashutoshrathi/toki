import Foundation

enum CLISerializers {
    static func providerJSON(_ provider: Provider) -> JSONValue {
        let slug = CLIProviderSlug.slug(for: provider)
        let supportsResets = provider == .codex || provider == .claudeCode
        let supportsQuota = ![.copilot, .zed].contains(provider)
        let supportsAgents = [.claudeCode, .codex, .grok, .antigravity, .openCode, .pi, .sarvamCode, .fx, .zed, .copilot].contains(provider)
        return .object([
            "slug": .string(slug),
            "display_name": .string(provider.displayName),
            "supports_quota": .bool(supportsQuota),
            "supports_resets": .bool(supportsResets),
            "supports_active_agents": .bool(supportsAgents),
            "consumer_tracked": .bool(provider.isConsumerTracked)
        ])
    }

    static func windowJSON(_ window: RateLimitWindow, scope: String, now: Date = Date()) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(windowSlug(window.label)),
            "label": .string(window.label),
            "scope": .string(scope),
            "percent_left": .int(window.percentLeft),
            "reset_hint": window.resetHint.map { .string($0) } ?? .null,
            "reset_at": window.resetAt.map { .string(CLIDateFormatter.iso8601UTC($0)) } ?? .null,
            "duration_seconds": window.duration.map { .int(Int($0.rounded())) } ?? .null
        ]
        if let expected = window.expectedRemainingRatio(at: now) {
            obj["expected_percent_left"] = .double((expected * 10000).rounded() / 100)
        } else {
            obj["expected_percent_left"] = .null
        }
        if let deviation = window.paceDeviation(at: now) {
            obj["pace_deviation_points"] = .int(deviation)
        } else {
            obj["pace_deviation_points"] = .null
        }
        return .object(obj)
    }

    static func windowSlug(_ label: String) -> String {
        let lowered = label.lowercased()
        if lowered.contains("5h") || lowered.contains("5-hour") || lowered.contains("five") { return "5h" }
        if lowered.contains("7d") || lowered.contains("7-day") || lowered.contains("week") { return "weekly" }
        if lowered.contains("month") || lowered.contains("30d") { return "monthly" }
        let cleaned = lowered.map { ($0.isLetter || $0.isNumber) ? $0 : "-" }
        return String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func grantJSON(_ grant: ResetGrantItem, queuePosition: Int) -> JSONValue {
        let eligible = grant.isNext && !(grant.requiresLimit && !grant.atLimit) && grant.count > 0
        let ineligibleReason: String?
        if grant.count <= 0 {
            ineligibleReason = "No credits remaining."
        } else if !grant.isNext {
            ineligibleReason = "Queued behind active reset."
        } else if grant.requiresLimit && !grant.atLimit {
            ineligibleReason = "Requires reaching rate limit first."
        } else {
            ineligibleReason = nil
        }
        return .object([
            "id": .string(grant.redemptionID ?? grant.id),
            "title": .string(grant.title),
            "kind": .string(grant.kind.rawValue),
            "count": .int(grant.count),
            "queue_position": .int(queuePosition),
            "is_next": .bool(grant.isNext),
            "requires_limit": .bool(grant.requiresLimit),
            "at_limit": .bool(grant.atLimit),
            "eligible": .bool(eligible),
            "ineligible_reason": ineligibleReason.map { .string($0) } ?? .null,
            "clears": .array(grant.clears.map { .string($0) }),
            "clears_summary": .string(grant.clearsDescription),
            "expiry_at": grant.expiry.map { .string(CLIDateFormatter.iso8601UTC($0)) } ?? .null,
            "status": .string(grant.statusDescription)
        ])
    }

    static func accountSnapshotJSON(
        _ snapshot: AccountSnapshot,
        observedAt: Date?,
        freshness: String,
        windowFilter: String? = nil,
        now: Date = Date()
    ) -> JSONValue {
        var windows: [JSONValue] = []
        for w in snapshot.planWindows {
            if let filter = windowFilter?.lowercased(), !matchesWindow(w, filter: filter) { continue }
            windows.append(windowJSON(w, scope: "plan", now: now))
        }
        for w in snapshot.modelWindows {
            if let filter = windowFilter?.lowercased(), !matchesWindow(w, filter: filter) { continue }
            windows.append(windowJSON(w, scope: "model", now: now))
        }
        let grants = snapshot.allResetGrants.enumerated().map { idx, grant in
            grantJSON(grant, queuePosition: idx + 1)
        }
        let supportsResets = snapshot.provider == .codex || snapshot.provider == .claudeCode
        return .object([
            "id": .string(snapshot.id),
            "name": .string(snapshot.name),
            "provider": .string(CLIProviderSlug.slug(for: snapshot.provider)),
            "provider_display_name": .string(snapshot.provider.displayName),
            "primary": .string(snapshot.primary),
            "subtitle": .string(snapshot.subtitle),
            "remaining_ratio": snapshot.remainingRatio.map { .double($0) } ?? .null,
            "percent_left": snapshot.remainingRatio.map { .int(Int(($0 * 100).rounded())) } ?? .null,
            "menu_bar_value": snapshot.menuBarValue.map { .string($0) } ?? .null,
            "freshness": .string(snapshot.isCached ? "cached" : freshness),
            "observed_at": observedAt.map { .string(CLIDateFormatter.iso8601UTC($0)) } ?? .null,
            "is_error": .bool(snapshot.isError),
            "is_sign_in_expired": .bool(snapshot.isSignInExpired),
            "is_agent_detection_only": .bool(snapshot.isAgentDetectionOnly),
            "can_adjust": .bool(snapshot.canAdjust),
            "supports_resets": .bool(supportsResets),
            "reset_credits_available": supportsResets ? .int(snapshot.resetCreditsAvailable) : .null,
            "reset_credit_expiry_at": snapshot.resetCreditExpiry.map { .string(CLIDateFormatter.iso8601UTC($0)) } ?? .null,
            "reset_grants": .array(grants),
            "windows": .array(windows),
            "last_activity_at": snapshot.lastActivity.map { .string(CLIDateFormatter.iso8601UTC($0)) } ?? .null
        ])
    }

    static func matchesWindow(_ window: RateLimitWindow, filter: String) -> Bool {
        let f = filter.lowercased()
        return windowSlug(window.label) == f || window.label.lowercased().contains(f)
    }

    static func activeAgentJSON(_ agent: ActiveAgent) -> JSONValue {
        let attentionObj: JSONValue
        if let attention = agent.attention {
            let kind = attention.kind == .question ? "question" : "permission"
            attentionObj = .object([
                "kind": .string(kind),
                "summary": .string(attention.summary)
            ])
        } else {
            attentionObj = .null
        }
        let usageObj: JSONValue
        if let usage = agent.sessionUsage {
            usageObj = .object([
                "cost": usage.cost.map { .double($0) } ?? .null,
                "currency": .string(usage.currencyCode),
                "tokens_input": .int(usage.tokensInput),
                "tokens_output": .int(usage.tokensOutput)
            ])
        } else {
            usageObj = .null
        }
        return .object([
            "id": .int(Int(agent.id)),
            "process_id": .int(Int(agent.processID)),
            "provider": .string(CLIProviderSlug.slug(for: agent.provider)),
            "provider_display_name": .string(agent.provider.displayName),
            "origin": .string(agent.origin == .process ? "process" : "thread_store"),
            "runtime": .string(agent.runtime),
            "memory_kb": .int(agent.memoryKB),
            "host_app": agent.hostApp.map { .string($0.displayName) } ?? .null,
            "branch": agent.branch.map { .string($0) } ?? .null,
            "needs_input": .bool(agent.needsInput),
            "attention": attentionObj,
            "can_open": .bool(agent.hasTerminalTarget || agent.hostApp != nil || agent.t3Thread != nil),
            "can_terminate": .bool(agent.canTerminate),
            "last_activity_at": agent.lastActivity.map { .string(CLIDateFormatter.iso8601UTC($0)) } ?? .null,
            "session_usage": usageObj
        ])
    }

    static func autoResetRulesJSON(_ prefs: AppPreferences) -> JSONValue {
        .object([
            "enabled": .bool(prefs.autoResetEnabled),
            "weekly_percent_left": prefs.autoResetWeeklyPercentLeft.map { .int($0) } ?? .null,
            "weekly_min_hours_remaining": .int(prefs.autoResetWeeklyMinHoursRemaining),
            "expiry_within_minutes": prefs.autoResetMinutesBeforeExpiry.map { .int($0) } ?? .null,
            "runs_while_app_active": .bool(true)
        ])
    }

    static func preferencesJSON(_ prefs: AppPreferences) -> JSONValue {
        .object([
            "dnd": .bool(prefs.dndEnabled),
            "notifications": .bool(prefs.notificationsEnabled),
            "low_quota_percent": .int(Int((prefs.lowQuotaThreshold * 100).rounded())),
            "notification_cooldown_minutes": .int(prefs.notificationCooldownMinutes),
            "session_warning_percent": .int(Int((prefs.sessionWarningThreshold * 100).rounded())),
            "history_retention_days": .int(prefs.historyRetentionDays),
            "menu_bar_mode": .string(menuBarModeSlug(prefs.menuBarMode)),
            "menu_bar_density": .string(prefs.menuBarDensity.rawValue),
            "menu_bar_pinned_providers": .array(prefs.menuBarPinnedProviders.map { .string(CLIProviderSlug.slug(for: $0)) }),
            "menu_bar_accounts": .object(prefs.menuBarAccounts.mapValues { .string($0) }),
            "quota_display_windows": .object(prefs.quotaDisplayWindows.mapValues { .string($0) }),
            "menu_bar_quota_windows": .object(prefs.menuBarQuotaWindows.mapValues { .string($0) }),
            "ai_insight": .bool(prefs.aiInsightEnabled),
            "quota_rings": .bool(prefs.quotaRingsEnabled),
            "festive_logo": .bool(prefs.festiveLogoEnabled),
            "notch_mode": .bool(prefs.notchModeEnabled),
            "notch_placement": .string(prefs.notchPlacement.rawValue),
            "rail_mode": .bool(prefs.railModeEnabled)
        ])
    }

    static func menuBarModeSlug(_ mode: MenuBarDisplayMode) -> String {
        switch mode {
        case .smart: return "smart"
        case .lowest: return "lowest"
        case .pinned: return "pinned"
        case .logoOnly: return "logo-only"
        }
    }

    static func parseMenuBarMode(_ raw: String) -> MenuBarDisplayMode? {
        switch raw.lowercased() {
        case "smart": return .smart
        case "lowest": return .lowest
        case "pinned": return .pinned
        case "logo-only", "logoonly", "logo_only": return .logoOnly
        default: return nil
        }
    }

    static func eventJSON(_ event: TokiEvent) -> JSONValue {
        .object([
            "id": .string(event.id.uuidString.lowercased()),
            "timestamp": .string(CLIDateFormatter.iso8601UTC(event.timestamp)),
            "kind": .string(event.kind.rawValue),
            "title": .string(event.title),
            "detail": .string(event.detail),
            "delivered_notification": .bool(event.deliveredNotification)
        ])
    }

    static func serviceStatusJSON(_ status: ServiceStatus) -> JSONValue {
        .object([
            "provider": .string(CLIProviderSlug.slug(for: status.provider)),
            "display_name": .string(status.provider.displayName),
            "level": .string(status.level.rawValue),
            "label": .string(status.level.label),
            "disrupted": .bool(status.level.isDisrupted),
            "headline": .string(status.headline),
            "detail": .string(status.detail),
            "page_url": .string(status.pageURL.absoluteString),
            "checked_at": .string(CLIDateFormatter.iso8601UTC(status.checkedAt))
        ])
    }

    static func redactedURL(_ rawURL: String?) -> String? {
        guard let rawURL, var components = URLComponents(string: rawURL) else { return rawURL }
        if let items = components.queryItems {
            components.queryItems = items.map { item in
                item.name == "token" ? URLQueryItem(name: "token", value: "<redacted>") : item
            }
        }
        if let fragment = components.fragment, fragment.contains("token=") {
            var fragComponents = URLComponents()
            fragComponents.percentEncodedQuery = fragment
            if let items = fragComponents.queryItems {
                fragComponents.queryItems = items.map { item in
                    item.name == "token" ? URLQueryItem(name: "token", value: "<redacted>") : item
                }
                components.percentEncodedFragment = fragComponents.percentEncodedQuery
            }
        }
        return components.url?.absoluteString ?? rawURL
    }

    static func formatUsageText(accounts: [JSONValue]) -> String {
        if accounts.isEmpty {
            return "No tracked accounts found."
        }
        var lines: [String] = []
        for account in accounts {
            let name = account["name"]?.stringValue ?? account["id"]?.stringValue ?? "Unknown"
            let id = account["id"]?.stringValue ?? ""
            let provider = account["provider_display_name"]?.stringValue ?? account["provider"]?.stringValue ?? ""
            let primary = account["primary"]?.stringValue ?? ""
            let freshness = account["freshness"]?.stringValue ?? "cached"
            var header = "\(name) [\(id)] (\(provider)): \(primary) [\(freshness)]"
            if let resets = account["reset_credits_available"]?.intValue, resets > 0 {
                header += " | resets: \(resets)"
            }
            lines.append(header)
            if let windows = account["windows"]?.arrayValue, !windows.isEmpty {
                for w in windows {
                    let label = w["label"]?.stringValue ?? w["id"]?.stringValue ?? ""
                    let left = w["percent_left"]?.intValue ?? 0
                    let resetHint = w["reset_hint"]?.stringValue
                    let dev = w["pace_deviation_points"]?.intValue
                    var row = "  - \(label): \(left)% left"
                    if let resetHint, !resetHint.isEmpty { row += " (\(resetHint))" }
                    if let dev {
                        let sign = dev >= 0 ? "+" : ""
                        row += " [pace \(sign)\(dev)pp]"
                    }
                    lines.append(row)
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func formatResetsText(accounts: [JSONValue]) -> String {
        if accounts.isEmpty {
            return "No reset-capable accounts found."
        }
        var lines: [String] = []
        for account in accounts {
            let name = account["name"]?.stringValue ?? ""
            let id = account["id"]?.stringValue ?? ""
            let count = account["reset_credits_available"]?.intValue ?? 0
            lines.append("\(name) [\(id)]: \(count) reset credit(s) available")
            if let grants = account["reset_grants"]?.arrayValue, !grants.isEmpty {
                for g in grants {
                    let gid = g["id"]?.stringValue ?? ""
                    let title = g["title"]?.stringValue ?? "Reset"
                    let status = g["status"]?.stringValue ?? ""
                    let clears = g["clears_summary"]?.stringValue ?? ""
                    let expiry = g["expiry_at"]?.stringValue
                    var row = "  - \(gid): \(title) (\(status), clears \(clears))"
                    if let expiry { row += " expires \(expiry)" }
                    lines.append(row)
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func formatAgentsText(agents: [JSONValue]) -> String {
        if agents.isEmpty {
            return "No active agents."
        }
        return agents.map { a in
            let id = a["id"]?.intValue ?? 0
            let provider = a["provider_display_name"]?.stringValue ?? a["provider"]?.stringValue ?? ""
            let runtime = a["runtime"]?.stringValue ?? ""
            let host = a["host_app"]?.stringValue ?? "terminal"
            let branch = a["branch"]?.stringValue.map { " (\($0))" } ?? ""
            let attn = a["attention"]?["kind"]?.stringValue.map { " [WAITING: \($0)]" } ?? ""
            return "#\(id) \(provider) via \(host)\(branch) up \(runtime)\(attn)"
        }.joined(separator: "\n")
    }

    static func formatStatusText(_ data: JSONValue) -> String {
        let appRunning = data["app_running"]?.boolValue ?? false
        let rcRunning = data["remote_control"]?["running"]?.boolValue ?? false
        let waiting = data["agents_awaiting_input"]?.intValue
        var lines: [String] = []
        let appLabel = appRunning ? "running" : "stopped"
        let rcLabel = rcRunning ? "on" : "off"
        let waitingLabel = waiting.map { "\($0)" } ?? "unknown"
        lines.append("Toki v\(UpdateChecker.installedVersion) | app: \(appLabel) | remote: \(rcLabel) | waiting agents: \(waitingLabel)")
        if let accounts = data["accounts"]?.arrayValue, !accounts.isEmpty {
            for a in accounts {
                let name = a["name"]?.stringValue ?? a["id"]?.stringValue ?? ""
                let primary = a["primary"]?.stringValue ?? ""
                let freshness = a["freshness"]?.stringValue ?? ""
                lines.append("  \(name): \(primary) (\(freshness))")
            }
        } else {
            lines.append("  No quota data yet. Run `toki usage` or `toki open`.")
        }
        return lines.joined(separator: "\n")
    }
}
