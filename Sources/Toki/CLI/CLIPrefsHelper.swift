import Foundation

enum CLIPrefsHelper {
    static func get(key: String, from prefs: AppPreferences) -> Result<JSONValue, CLICommandFailure> {
        let all = CLISerializers.preferencesJSON(prefs)
        guard let dict = all.objectValue else {
            return .failure(CLICommandFailure(
                command: "prefs get",
                code: "operation_failed",
                message: "Could not read preferences.",
                exitCode: .operationFailed
            ))
        }
        let normalized = key.replacingOccurrences(of: "-", with: "_").lowercased()
        guard let value = dict[normalized] else {
            return .failure(CLICommandFailure(
                command: "prefs get",
                code: "invalid_arguments",
                message: "Unknown preference key `\(key)`. Run `toki prefs list` to see available keys.",
                exitCode: .invalidArguments
            ))
        }
        return .success(value)
    }

    static func apply(key: String, rawValue: String, to prefs: AppPreferences) -> Result<AppPreferences, CLICommandFailure> {
        var next = prefs
        let normalized = key.replacingOccurrences(of: "-", with: "_").lowercased()
        func parseBool(_ raw: String) -> Bool? {
            switch raw.lowercased() {
            case "true", "on", "yes", "1": return true
            case "false", "off", "no", "0": return false
            default: return nil
            }
        }
        func invalid(_ msg: String) -> Result<AppPreferences, CLICommandFailure> {
            .failure(CLICommandFailure(
                command: "prefs set",
                code: "invalid_arguments",
                message: msg,
                exitCode: .invalidArguments
            ))
        }

        switch normalized {
        case "dnd":
            guard let v = parseBool(rawValue) else { return invalid("`dnd` expects on|off or true|false.") }
            next.dndEnabled = v
        case "notifications":
            guard let v = parseBool(rawValue) else { return invalid("`notifications` expects on|off or true|false.") }
            next.notificationsEnabled = v
        case "low_quota_percent":
            guard let v = Int(rawValue), (5...50).contains(v) else { return invalid("`low-quota-percent` expects an integer from 5 to 50.") }
            next.lowQuotaThreshold = Double(v) / 100.0
        case "notification_cooldown_minutes":
            guard let v = Int(rawValue), (5...360).contains(v) else { return invalid("`notification-cooldown-minutes` expects an integer from 5 to 360.") }
            next.notificationCooldownMinutes = v
        case "session_warning_percent":
            guard let v = Int(rawValue), (5...40).contains(v) else { return invalid("`session-warning-percent` expects an integer from 5 to 40.") }
            next.sessionWarningThreshold = Double(v) / 100.0
        case "history_retention_days":
            guard let v = Int(rawValue), (1...60).contains(v) else { return invalid("`history-retention-days` expects an integer from 1 to 60.") }
            next.historyRetentionDays = v
        case "menu_bar_mode":
            guard let mode = CLISerializers.parseMenuBarMode(rawValue) else {
                return invalid("`menu-bar-mode` expects smart|lowest|pinned|logo-only.")
            }
            next.menuBarMode = mode
        case "menu_bar_density":
            guard let density = MenuBarDensity(rawValue: rawValue.lowercased()) else {
                return invalid("`menu-bar-density` expects comfortable|compact|stacked.")
            }
            next.menuBarDensity = density
        case "menu_bar_pinned_providers":
            let parts = rawValue.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var providers: [Provider] = []
            for part in parts {
                guard let provider = CLIProviderSlug.parse(part) else {
                    return invalid("Unknown provider `\(part)` in `menu-bar-pinned-providers`.")
                }
                if !providers.contains(provider) { providers.append(provider) }
            }
            next.menuBarPinnedProviders = providers
        case "menu_bar_accounts", "quota_display_windows", "menu_bar_quota_windows":
            guard let data = rawValue.data(using: .utf8),
                  let map = try? JSONDecoder().decode([String: String].self, from: data) else {
                return invalid("`\(key)` expects a JSON object mapping string keys to string values.")
            }
            switch normalized {
            case "menu_bar_accounts": next.menuBarAccounts = map
            case "quota_display_windows": next.quotaDisplayWindows = map
            default: next.menuBarQuotaWindows = map
            }
        case "ai_insight":
            guard let v = parseBool(rawValue) else { return invalid("`ai-insight` expects on|off or true|false.") }
            next.aiInsightEnabled = v
        case "quota_rings":
            guard let v = parseBool(rawValue) else { return invalid("`quota-rings` expects on|off or true|false.") }
            next.quotaRingsEnabled = v
        case "festive_logo":
            guard let v = parseBool(rawValue) else { return invalid("`festive-logo` expects on|off or true|false.") }
            next.festiveLogoEnabled = v
        case "notch_mode":
            guard let v = parseBool(rawValue) else { return invalid("`notch-mode` expects on|off or true|false.") }
            next.notchModeEnabled = v
        case "notch_placement":
            guard let placement = NotchPlacement(rawValue: rawValue.lowercased()) else {
                return invalid("`notch-placement` expects hanging|sideways|around.")
            }
            next.notchPlacement = placement
        case "rail_mode":
            guard let v = parseBool(rawValue) else { return invalid("`rail-mode` expects on|off or true|false.") }
            next.railModeEnabled = v
        default:
            return invalid("Unknown preference key `\(key)`. Run `toki prefs list` to see available keys.")
        }
        return .success(next)
    }

    static func applyAutoResetRules(
        enabledRaw: String?,
        weeklyLeftRaw: String?,
        weeklyMinHoursRaw: String?,
        expiryMinutesRaw: String?,
        to prefs: AppPreferences
    ) -> Result<(AppPreferences, expandsRedemption: Bool), CLICommandFailure> {
        var next = prefs
        func invalid(_ msg: String) -> Result<(AppPreferences, expandsRedemption: Bool), CLICommandFailure> {
            .failure(CLICommandFailure(
                command: "resets rules set",
                code: "invalid_arguments",
                message: msg,
                exitCode: .invalidArguments
            ))
        }
        var changed = false

        if let enabledRaw {
            changed = true
            switch enabledRaw.lowercased() {
            case "on", "true", "yes", "1": next.autoResetEnabled = true
            case "off", "false", "no", "0": next.autoResetEnabled = false
            default: return invalid("--enabled expects on|off.")
            }
        }
        if let weeklyLeftRaw {
            changed = true
            if weeklyLeftRaw.lowercased() == "off" || weeklyLeftRaw.lowercased() == "none" {
                next.autoResetWeeklyPercentLeft = nil
            } else if let pct = Int(weeklyLeftRaw), (0...99).contains(pct) {
                next.autoResetWeeklyPercentLeft = pct
            } else {
                return invalid("--weekly-left expects 0..99 or off.")
            }
        }
        if let weeklyMinHoursRaw {
            changed = true
            guard let hours = Int(weeklyMinHoursRaw), (1...168).contains(hours) else {
                return invalid("--weekly-min-hours expects 1..168.")
            }
            next.autoResetWeeklyMinHoursRemaining = hours
        }
        if let expiryMinutesRaw {
            changed = true
            if expiryMinutesRaw.lowercased() == "off" || expiryMinutesRaw.lowercased() == "none" {
                next.autoResetMinutesBeforeExpiry = nil
            } else if let mins = Int(expiryMinutesRaw), (1...60).contains(mins) {
                next.autoResetMinutesBeforeExpiry = mins
            } else {
                return invalid("--expiry-within-minutes expects 1..60 or off.")
            }
        }
        guard changed else {
            return invalid("Provide at least one flag: --enabled, --weekly-left, --weekly-min-hours, or --expiry-within-minutes.")
        }

        let expands = (!prefs.autoResetEnabled && next.autoResetEnabled)
            || (next.autoResetEnabled && (
                (next.autoResetWeeklyPercentLeft ?? -1) > (prefs.autoResetWeeklyPercentLeft ?? -1)
                || next.autoResetWeeklyMinHoursRemaining < prefs.autoResetWeeklyMinHoursRemaining
                || (next.autoResetMinutesBeforeExpiry ?? -1) > (prefs.autoResetMinutesBeforeExpiry ?? -1)
            ))
        return .success((next, expands))
    }
}
