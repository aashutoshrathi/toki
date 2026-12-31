using Toki.Core.Claude;

namespace Toki.Core.Tests;

internal static class SignInExpiryTests {
    private static readonly DateTimeOffset Now = new(2026, 12, 30, 12, 0, 0, TimeSpan.Zero);

    internal static async Task RunAsync() {
        TestHarness.Run("claude sign-in expiry survives directory discovery", () => {
            using var temp = new TempDirectory();
            var home = Path.Combine(temp.Path, "home");
            var config = Path.Combine(home, ".claude");
            Directory.CreateDirectory(config);
            var expired = Now.AddMinutes(-5).ToUnixTimeMilliseconds();
            File.WriteAllText(
                Path.Combine(config, ClaudeCredentialReader.CredentialsFileName),
                "{\"claudeAiOauth\":{\"accessToken\":\"token-123\",\"expiresAt\":" + expired + "}}");
            TestHarness.Throws<SignInExpiredException>(
                () => ClaudeCredentialReader.Load(new AppSettings(), new Dictionary<string, string?>(), home, Now),
                "expired");
        });

        await TestHarness.RunAsync("usage reader marks an expired sign-in on the snapshot", async () => {
            var snapshots = await UsageReader.RefreshAsync(
                new AppSettings(),
                CancellationToken.None,
                (_, _) => throw new SignInExpiredException("Claude Code sign-in expired."),
                (_, _) => Task.FromResult(new ProviderSnapshot("codex", "Codex", "ok", Array.Empty<QuotaWindow>(), null, Now)));
            TestHarness.True(snapshots[0].SignInExpired, "the expired flag must reach the snapshot");
            TestHarness.True(!snapshots[1].SignInExpired, "other providers must stay unflagged");
        });

        TestHarness.Run("sign-in expiry alerts once per expiry and skips the generic error row", () => {
            var tracker = new ActivityTracker();
            ProviderSnapshot Expired() => new("claude-code", "Claude Code", "Unavailable", Array.Empty<QuotaWindow>(),
                "Claude Code sign-in expired.", Now) { SignInExpired = true };
            ProviderSnapshot Healthy() => new("claude-code", "Claude Code", "ok", Array.Empty<QuotaWindow>(), null, Now);

            TestHarness.Equal(1, tracker.Observe([Expired()], Now).Count, "the first expiry must alert");
            TestHarness.Equal(0, tracker.Observe([Expired()], Now).Count, "a continuing expiry must not repeat");
            TestHarness.True(!tracker.Events.Any(entry => entry.Detail.Contains("is unavailable", StringComparison.Ordinal)),
                "an expired sign-in must not also record the generic unavailable row");
            TestHarness.Equal(0, tracker.Observe([Healthy()], Now).Count, "a healthy refresh is not an expiry");
            TestHarness.True(tracker.Events.Any(entry => entry.Detail.Contains("recovered", StringComparison.Ordinal)),
                "recovery must still be recorded");
            TestHarness.Equal(1, tracker.Observe([Expired()], Now).Count, "a later expiry is a new episode");
        });
    }
}
