using System.Text.Json;

namespace Toki.Core.Codex;

internal sealed record CodexAppServerPayload(JsonElement? RateLimits, JsonElement? Account);

internal static class CodexUsageParser {
    internal sealed record ParsedUsage(IReadOnlyList<QuotaWindow> Windows, string Detail, CodexResetCredits? ResetCredits);

    internal const int MaximumResetCredits = 10_000;
    private const double MillisecondsThreshold = 100_000_000_000;
    private static readonly long EarliestExpirySeconds = DateTimeOffset.MinValue.ToUnixTimeSeconds();
    private const double LatestExpirySeconds = 64_092_211_200;
    private static readonly string[] CreditIdKeys = ["id", "creditId", "creditID"];

    internal static ParsedUsage Parse(JsonElement? rateLimits, JsonElement? account) {
        if (rateLimits is not { ValueKind: JsonValueKind.Object } root) {
            throw new ProviderException("Codex usage unavailable");
        }
        var limits = PreferredLimits(root);
        var windows = new List<QuotaWindow>();
        AppendWindow(limits, "primary", "5h", windows);
        AppendWindow(limits, "secondary", "7d", windows);
        // Codex can put the weekly limit in its primary slot. Display the shorter window first.
        if (windows.Count == 2 && windows[0].Label == "7d" && windows[1].Label == "5h") {
            (windows[0], windows[1]) = (windows[1], windows[0]);
        }
        if (windows.Count == 0) {
            throw new ProviderException("Codex usage unavailable");
        }
        var plan = JsonHelpers.TryGetString(limits, "planType");
        var email = AccountEmail(account);
        var detail = plan is not null
            ? "OpenAI Codex - " + plan
            : email ?? "OpenAI Codex rate limits";
        return new ParsedUsage(windows, detail, ParseResetCredits(root));
    }

    private static CodexResetCredits? ParseResetCredits(JsonElement root) {
        if (!root.TryGetProperty("rateLimitResetCredits", out var resetCredits)
            || resetCredits.ValueKind != JsonValueKind.Object) {
            return null;
        }
        var available = AvailableExpirations(resetCredits);
        var count = JsonHelpers.TryGetDouble(resetCredits, "availableCount", out var reported)
            ? SaneCount(reported)
            : available.Count;
        var expirations = new List<DateTimeOffset?>(count);
        for (var index = 0; index < count; index++) {
            expirations.Add(index < available.Count ? available[index] : null);
        }
        return new CodexResetCredits(count, expirations);
    }

    private static int SaneCount(double value) {
        if (value < 0) {
            return 0;
        }
        return value >= MaximumResetCredits ? MaximumResetCredits : (int)Math.Truncate(value);
    }

    private static List<DateTimeOffset?> AvailableExpirations(JsonElement resetCredits) {
        var result = new List<DateTimeOffset?>();
        if (!resetCredits.TryGetProperty("credits", out var credits) || credits.ValueKind != JsonValueKind.Array) {
            return result;
        }
        var entries = new List<(string? Id, DateTimeOffset? Expiry)>();
        var scanned = 0;
        foreach (var credit in credits.EnumerateArray()) {
            if (scanned++ >= MaximumResetCredits) {
                break;
            }
            if (credit.ValueKind != JsonValueKind.Object || IsUnavailable(credit)) {
                continue;
            }
            entries.Add((CreditId(credit), CreditExpiry(credit)));
        }
        var sorted = entries
            .OrderBy(entry => entry.Expiry is null ? 1 : 0)
            .ThenBy(entry => entry.Expiry ?? DateTimeOffset.MinValue);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var entry in sorted) {
            if (entry.Id is not null && !seen.Add(entry.Id)) {
                continue;
            }
            result.Add(entry.Expiry);
        }
        return result;
    }

    private static bool IsUnavailable(JsonElement credit) {
        var status = JsonHelpers.TryGetString(credit, "status");
        if (status is null) {
            return false;
        }
        return status.Trim().ToLowerInvariant() is "unavailable" or "not_available" or "redeemed" or "expired" or "consumed" or "used";
    }

    private static string? CreditId(JsonElement credit) {
        foreach (var key in CreditIdKeys) {
            if (!credit.TryGetProperty(key, out var raw)) {
                continue;
            }
            if (raw.ValueKind != JsonValueKind.String) {
                return null;
            }
            var value = raw.GetString();
            return string.IsNullOrEmpty(value) ? null : value;
        }
        return null;
    }

    private static DateTimeOffset? CreditExpiry(JsonElement credit) {
        if (JsonHelpers.TryGetDouble(credit, "expiresAt", out var value)) {
            var normalized = value > MillisecondsThreshold ? value / 1000 : value;
            if (normalized < EarliestExpirySeconds || normalized > LatestExpirySeconds) {
                return null;
            }
            return DateTimeOffset.FromUnixTimeMilliseconds((long)(normalized * 1000));
        }
        return JsonHelpers.TryGetDateTimeOffset(credit, "expiresAt");
    }

    private static JsonElement PreferredLimits(JsonElement root) {
        if (root.TryGetProperty("rateLimitsByLimitId", out var byId)
            && byId.ValueKind == JsonValueKind.Object
            && byId.TryGetProperty("codex", out var codex)
            && codex.ValueKind == JsonValueKind.Object) {
            return codex;
        }
        if (root.TryGetProperty("rateLimits", out var limits) && limits.ValueKind == JsonValueKind.Object) {
            return limits;
        }
        return root;
    }

    private static void AppendWindow(JsonElement limits, string property, string fallbackLabel, List<QuotaWindow> windows) {
        if (!limits.TryGetProperty(property, out var window) || window.ValueKind != JsonValueKind.Object) {
            return;
        }
        if (!JsonHelpers.TryGetDouble(window, "usedPercent", out var usedPercent)) {
            return;
        }
        windows.Add(new QuotaWindow(
            WindowLabel(window, fallbackLabel),
            Math.Clamp(usedPercent, 0, 100),
            JsonHelpers.TryGetDateTimeOffset(window, "resetsAt")));
    }

    private static string WindowLabel(JsonElement window, string fallback) {
        if (!JsonHelpers.TryGetDouble(window, "windowDurationMins", out var minutes)) {
            return fallback;
        }
        if (minutes == 300) {
            return "5h";
        }
        if (minutes == 10080) {
            return "7d";
        }
        if (minutes >= 1440) {
            return (int)(minutes / 1440) + "d";
        }
        if (minutes >= 60) {
            return (int)(minutes / 60) + "h";
        }
        return (int)minutes + "m";
    }

    private static string? AccountEmail(JsonElement? account) {
        if (account is not { ValueKind: JsonValueKind.Object } root) {
            return null;
        }
        if (!root.TryGetProperty("account", out var accountObject) || accountObject.ValueKind != JsonValueKind.Object) {
            return null;
        }
        return JsonHelpers.TryGetString(accountObject, "email");
    }
}
