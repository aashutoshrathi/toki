using System.Text.Json;
using Toki.Core.Codex;

namespace Toki.Core.Tests;

internal static class CodexResetCreditTests {
    internal static void Run() {
        TestHarness.Run("codex reset credits expose count and individual expirations", () => {
            var parsed = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":2,"credits":[
                   {"id":"later","status":"available","expiresAt":2000000200},
                   {"id":"soon","status":"available","expiresAt":2000000100}]}}
                """);
            var credits = parsed.ResetCredits!;
            TestHarness.Equal(2, credits.Count);
            TestHarness.Equal(2, credits.Expirations.Count);
            TestHarness.Equal<DateTimeOffset?>(At(2000000100), credits.Expirations[0]);
            TestHarness.Equal<DateTimeOffset?>(At(2000000200), credits.Expirations[1]);
        });

        TestHarness.Run("codex reset credits keep null dates for credits without expiry", () => {
            var parsed = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":2,"credits":[
                   {"id":"dated","status":"available","expiresAt":2000000100},
                   {"id":"never","status":"available","expiresAt":null}]}}
                """);
            var credits = parsed.ResetCredits!;
            TestHarness.Equal(2, credits.Count);
            TestHarness.Equal<DateTimeOffset?>(At(2000000100), credits.Expirations[0]);
            TestHarness.Equal<DateTimeOffset?>(null, credits.Expirations[1]);
        });

        TestHarness.Run("codex reset credits report count when detail array is absent", () => {
            var parsed = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":2}}
                """);
            var credits = parsed.ResetCredits!;
            TestHarness.Equal(2, credits.Count);
            TestHarness.Equal(2, credits.Expirations.Count);
            TestHarness.True(credits.Expirations.All(expiry => expiry is null), "unknown dates should stay null");
        });

        TestHarness.Run("codex reset credits pad partial details with null dates", () => {
            var parsed = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":3,"credits":[
                   {"id":"known","status":"available","expiresAt":2000000100}]}}
                """);
            var credits = parsed.ResetCredits!;
            TestHarness.Equal(3, credits.Count);
            TestHarness.Equal<DateTimeOffset?>(At(2000000100), credits.Expirations[0]);
            TestHarness.Equal<DateTimeOffset?>(null, credits.Expirations[1]);
            TestHarness.Equal<DateTimeOffset?>(null, credits.Expirations[2]);
        });

        TestHarness.Run("codex reset credits are absent when the payload omits them", () => {
            var parsed = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}}}
                """);
            TestHarness.Equal<CodexResetCredits?>(null, parsed.ResetCredits);
            TestHarness.Equal(1, parsed.Windows.Count);
        });

        TestHarness.Run("codex reset credits ignore redeemed and duplicate credits", () => {
            var parsed = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":2,"credits":[
                   {"id":"redeemed","status":"redeemed","expiresAt":2000000000},
                   {"id":"live","status":"available","expiresAt":2000000300},
                   {"id":"live","status":"available","expiresAt":2000100000}]}}
                """);
            var credits = parsed.ResetCredits!;
            TestHarness.Equal(2, credits.Count);
            TestHarness.Equal<DateTimeOffset?>(At(2000000300), credits.Expirations[0]);
            TestHarness.Equal<DateTimeOffset?>(null, credits.Expirations[1]);
        });

        TestHarness.Run("codex reset credits keep a zero count", () => {
            var parsed = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":0,"credits":[]}}
                """);
            var credits = parsed.ResetCredits!;
            TestHarness.Equal(0, credits.Count);
            TestHarness.Equal(0, credits.Expirations.Count);
        });

        TestHarness.Run("codex reset credits clamp malformed counts", () => {
            var negative = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":-1,"credits":[{"id":"x","expiresAt":2000000100}]}}
                """).ResetCredits!;
            TestHarness.Equal(0, negative.Count);
            TestHarness.Equal(0, negative.Expirations.Count);

            var huge = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":1.7976931348623157e308}}
                """).ResetCredits!;
            TestHarness.Equal(CodexUsageParser.MaximumResetCredits, huge.Count);
            TestHarness.Equal(CodexUsageParser.MaximumResetCredits, huge.Expirations.Count);
        });

        TestHarness.Run("codex reset credits reject out-of-range dates", () => {
            var invalid = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":2,"credits":[
                   {"id":"before-dotnet-epoch","expiresAt":-63000000000},
                   {"id":"invalid","status":"available","expiresAt":1.7976931348623157e308}]}}
                """).ResetCredits!;
            TestHarness.Equal(2, invalid.Count);
            TestHarness.Equal<DateTimeOffset?>(null, invalid.Expirations[1]);
            TestHarness.Equal<DateTimeOffset?>(null, invalid.Expirations[0]);

            var millis = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":1,"credits":[
                   {"id":"millis","status":"available","expiresAt":2000000100000}]}}
                """).ResetCredits!;
            TestHarness.Equal<DateTimeOffset?>(At(2000000100), millis.Expirations[0]);
        });

        TestHarness.Run("codex reset credits parse ISO string dates", () => {
            var parsed = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":1,"credits":[
                   {"id":"iso","status":"available","expiresAt":"2033-05-18T03:33:20Z"}]}}
                """);
            TestHarness.Equal<DateTimeOffset?>(At(2000000000), parsed.ResetCredits!.Expirations[0]);
        });

        TestHarness.Run("codex reset credits preserve quota when the block is malformed", () => {
            var parsed = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":"unexpected"}
                """);
            TestHarness.Equal<CodexResetCredits?>(null, parsed.ResetCredits);
            TestHarness.Equal(1, parsed.Windows.Count);
            TestHarness.Equal(75.0, parsed.Windows[0].RemainingPercent);
        });

        TestHarness.Run("codex reset credits bound available details after skipping redeemed credits", () => {
            var entries = string.Join(",", Enumerable.Range(0, CodexUsageParser.MaximumResetCredits + 50)
                .Select(index => "{\"id\":\"c" + index + "\",\"status\":\"available\",\"expiresAt\":" + (2000000000 + index) + "}"));
            var parsed = Parse("""
                {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}},
                 "rateLimitResetCredits":{"availableCount":20000,"credits":[
                """ + string.Concat(Enumerable.Repeat("{\"status\":\"redeemed\"},", CodexUsageParser.MaximumResetCredits)) + entries + "]}}");
            var credits = parsed.ResetCredits!;
            TestHarness.Equal(CodexUsageParser.MaximumResetCredits, credits.Count);
            TestHarness.Equal(CodexUsageParser.MaximumResetCredits, credits.Expirations.Count);
            TestHarness.True(credits.Expirations.All(expiry => expiry is not null), "every bounded credit should keep its date");
        });
    }

    private static CodexUsageParser.ParsedUsage Parse(string json) {
        using var document = JsonDocument.Parse(json);
        return CodexUsageParser.Parse(document.RootElement, null);
    }

    private static DateTimeOffset At(long unixSeconds) => DateTimeOffset.FromUnixTimeSeconds(unixSeconds);
}
