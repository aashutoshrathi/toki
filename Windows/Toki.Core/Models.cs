namespace Toki.Core;

public sealed record AppSettings(
    string? ClaudeConfigDirectory = null,
    string? CodexHome = null,
    string? CodexExecutable = null,
    bool NotificationsEnabled = true,
    bool DoNotDisturb = false,
    bool HideSensitiveInfo = false,
    bool FestiveLogo = true);

public sealed record QuotaWindow(string Label, double UsedPercent, DateTimeOffset? ResetsAt) {
    public double RemainingPercent => Math.Clamp(100 - UsedPercent, 0, 100);
}

public sealed record CodexResetCredits(int Count, IReadOnlyList<DateTimeOffset?> Expirations);

internal enum ProviderSetup { None, ClaudeCode, CodexInstall, CodexSignIn }

public sealed record ProviderSnapshot(
    string Id,
    string Name,
    string Detail,
    IReadOnlyList<QuotaWindow> Windows,
    string? Error,
    DateTimeOffset CheckedAt,
    CodexResetCredits? ResetCredits = null) {
    internal ProviderSetup Setup { get; init; }

    /// <summary>True while the provider's stored sign-in has expired, so the UI can alert once.</summary>
    internal bool SignInExpired { get; init; }
}
