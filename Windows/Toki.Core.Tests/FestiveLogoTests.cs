namespace Toki.Core.Tests;

internal static class FestiveLogoTests {
    internal static void Run() {
        TestHarness.Run("festive logo follows the holiday schedule", () => {
            LogoDecoration On(int month, int day) => FestiveLogo.Active(new DateTimeOffset(2026, month, day, 12, 0, 0, TimeSpan.Zero));
            TestHarness.Equal(LogoDecoration.None, On(12, 22));
            TestHarness.Equal(LogoDecoration.SantaHat, On(12, 23));
            TestHarness.Equal(LogoDecoration.SantaHat, On(12, 28));
            TestHarness.Equal(LogoDecoration.Both, On(12, 29));
            TestHarness.Equal(LogoDecoration.NewYearLights, On(12, 30));
            TestHarness.Equal(LogoDecoration.NewYearLights, On(12, 31));
            TestHarness.Equal(LogoDecoration.NewYearLights, On(1, 1));
            TestHarness.Equal(LogoDecoration.NewYearLights, On(1, 2));
            TestHarness.Equal(LogoDecoration.None, On(1, 3));
        });

        TestHarness.Run("festive logo switch turns every decoration off", () => {
            var newYear = new DateTimeOffset(2026, 12, 30, 12, 0, 0, TimeSpan.Zero);
            TestHarness.Equal(LogoDecoration.None, FestiveLogo.Visible(false, newYear));
            TestHarness.Equal(LogoDecoration.NewYearLights, FestiveLogo.Visible(true, newYear));
        });

        TestHarness.Run("festive logo setting defaults on and round-trips", () => {
            TestHarness.True(new AppSettings().FestiveLogo, "festive decor should default on");
            using var temp = new TempDirectory();
            var path = Path.Combine(temp.Path, "windows-settings.json");
            SettingsStore.SaveTo(path, new AppSettings(FestiveLogo: false));
            TestHarness.True(!SettingsStore.LoadFrom(path).FestiveLogo, "the switch must persist");
            File.WriteAllText(path, "{\"claudeConfigDirectory\":\"/claude\"}");
            TestHarness.True(SettingsStore.LoadFrom(path).FestiveLogo, "older settings files keep the default");
        });
    }
}
