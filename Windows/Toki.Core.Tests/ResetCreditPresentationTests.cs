using Toki.Core;
using Toki.Windows;

namespace Toki.Core.Tests;

internal static class ResetCreditPresentationTests {
    internal static void Run() {
        TestHarness.Run("reset credits list every known date and state missing dates", () => {
            var first = new DateTimeOffset(2033, 5, 18, 3, 33, 20, TimeSpan.Zero);
            var second = first.AddDays(4);
            var credits = new CodexResetCredits(3, new DateTimeOffset?[] { first, null, second });
            var rows = ResetCreditPresentation.Rows(credits);
            TestHarness.Equal(3, rows.Count);
            TestHarness.Equal("Credit 1", rows[0].Label);
            TestHarness.Equal($"expires {first.ToLocalTime():ddd, MMM d, h:mm tt} (local)", rows[0].Detail);
            TestHarness.True(rows[0].HasExpiry, "a known date must be marked as known");
            TestHarness.Equal("Credit 2", rows[1].Label);
            TestHarness.Equal("no expiry reported", rows[1].Detail);
            TestHarness.True(!rows[1].HasExpiry, "a missing date must be marked as missing");
            TestHarness.Equal($"expires {second.ToLocalTime():ddd, MMM d, h:mm tt} (local)", rows[2].Detail);
            TestHarness.Equal("3 available", ResetCreditPresentation.Summary(credits));
            TestHarness.Equal<string?>(null, ResetCreditPresentation.OverflowNote(credits));
        });

        TestHarness.Run("reset credits keep a zero count without listing rows", () => {
            var credits = new CodexResetCredits(0, []);
            TestHarness.Equal(0, ResetCreditPresentation.Rows(credits).Count);
            TestHarness.Equal("None available", ResetCreditPresentation.Summary(credits));
            TestHarness.Equal<string?>(null, ResetCreditPresentation.OverflowNote(credits));
        });

        TestHarness.Run("reset credits treat a negative count as zero", () => {
            var credits = new CodexResetCredits(-4, []);
            TestHarness.Equal(0, ResetCreditPresentation.AvailableCount(credits));
            TestHarness.Equal(0, ResetCreditPresentation.Rows(credits).Count);
            TestHarness.Equal("None available", ResetCreditPresentation.Summary(credits));
        });

        TestHarness.Run("reset credits state missing dates when details are shorter than the count", () => {
            var known = new DateTimeOffset(2033, 5, 18, 3, 33, 20, TimeSpan.Zero);
            var credits = new CodexResetCredits(3, new DateTimeOffset?[] { known });
            var rows = ResetCreditPresentation.Rows(credits);
            TestHarness.Equal(3, rows.Count);
            TestHarness.True(rows[0].HasExpiry, "the reported date must be kept");
            TestHarness.Equal("no expiry reported", rows[1].Detail);
            TestHarness.Equal("no expiry reported", rows[2].Detail);
        });

        TestHarness.Run("reset credits bound huge inventories and report the remainder", () => {
            var start = new DateTimeOffset(2033, 5, 18, 3, 33, 20, TimeSpan.Zero);
            var expirations = Enumerable.Range(0, 5000).Select(index => (DateTimeOffset?)start.AddMinutes(index)).ToArray();
            var credits = new CodexResetCredits(5000, expirations);
            var rows = ResetCreditPresentation.Rows(credits);
            TestHarness.Equal(ResetCreditPresentation.MaxListedCredits, rows.Count);
            TestHarness.Equal($"{5000:N0} available", ResetCreditPresentation.Summary(credits));
            TestHarness.Equal($"+ {5000 - ResetCreditPresentation.MaxListedCredits:N0} more credits not listed", ResetCreditPresentation.OverflowNote(credits));
        });

        TestHarness.Run("reset credits ignore dates beyond the reported count", () => {
            var start = new DateTimeOffset(2033, 5, 18, 3, 33, 20, TimeSpan.Zero);
            var credits = new CodexResetCredits(1, new DateTimeOffset?[] { start, start.AddDays(1) });
            var rows = ResetCreditPresentation.Rows(credits);
            TestHarness.Equal(1, rows.Count);
            TestHarness.Equal($"expires {start.ToLocalTime():ddd, MMM d, h:mm tt} (local)", rows[0].Detail);
        });
    }
}
