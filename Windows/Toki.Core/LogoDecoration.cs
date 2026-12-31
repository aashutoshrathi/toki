namespace Toki.Core;

public enum LogoDecoration {
    None,
    SantaHat,
    NewYearLights,
    Both
}

/// <summary>
/// The holiday decor the popover logo wears, matching the macOS schedule: a Santa hat from
/// 23 to 28 December, both on 29 December, and New Year lights from 30 December to 2 January.
/// Dates follow the local day.
/// </summary>
public static class FestiveLogo {
    public static LogoDecoration Active(DateTimeOffset localDate) {
        var month = localDate.Month;
        var day = localDate.Day;
        if (month == 12 && day is >= 23 and <= 28) {
            return LogoDecoration.SantaHat;
        }
        if (month == 12 && day == 29) {
            return LogoDecoration.Both;
        }
        if ((month == 12 && day >= 30) || (month == 1 && day <= 2)) {
            return LogoDecoration.NewYearLights;
        }
        return LogoDecoration.None;
    }

    public static LogoDecoration Visible(bool enabled, DateTimeOffset localDate) =>
        enabled ? Active(localDate) : LogoDecoration.None;
}
