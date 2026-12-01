using Toki.Core;

namespace Toki.Windows;

internal sealed record ResetCreditRow(string Label, string Detail, bool HasExpiry);

internal static class ResetCreditPresentation {
    internal const int MaxListedCredits = 8;

    internal static int AvailableCount(CodexResetCredits credits) => Math.Max(0, credits.Count);

    internal static string Summary(CodexResetCredits credits) {
        var count = AvailableCount(credits);
        return count == 0 ? "None available" : $"{count:N0} available";
    }

    internal static IReadOnlyList<ResetCreditRow> Rows(CodexResetCredits credits) {
        var count = AvailableCount(credits);
        var listed = Math.Min(count, MaxListedCredits);
        var expirations = credits.Expirations;
        var rows = new List<ResetCreditRow>(listed);
        for (var index = 0; index < listed; index++) {
            var expiry = expirations is not null && index < expirations.Count ? expirations[index] : null;
            rows.Add(new ResetCreditRow(
                $"Credit {index + 1}",
                expiry is { } date ? $"expires {date.ToLocalTime():ddd, MMM d, h:mm tt} (local)" : "no expiry reported",
                expiry is not null));
        }
        return rows;
    }

    internal static string? OverflowNote(CodexResetCredits credits) {
        var hidden = AvailableCount(credits) - Math.Min(AvailableCount(credits), MaxListedCredits);
        return hidden > 0 ? $"+ {hidden:N0} more credits not listed" : null;
    }
}
