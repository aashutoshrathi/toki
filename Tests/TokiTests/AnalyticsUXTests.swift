import XCTest
@testable import Toki

final class AnalyticsUXTests: XCTestCase {
    func testPercentTextRoundsInsteadOfTruncating() {
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0.999), "100%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0.994), "99%")
        // A nearly exhausted account must not read as fully empty.
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0.004), "0%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0.006), "1%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0.5), "50%")
    }

    func testPercentTextClampsOutOfRangeRatios() {
        XCTAssertEqual(SpendAnalyticsPanel.percentText(-0.2), "0%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(1.4), "100%")
    }

    func testSpendStatusTextBeforeFirstLoadIsNil() {
        XCTAssertNil(SpendAnalyticsPanel.spendStatusText(isUpdating: false, loadedAt: nil))
    }

    func testSpendStatusTextWhileRevalidating() {
        XCTAssertEqual(
            SpendAnalyticsPanel.spendStatusText(isUpdating: true, loadedAt: Date()),
            "Updating\u{2026}"
        )
    }

    func testSpendStatusTextSameDayShowsClockTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let loadedAt = calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 9, minute: 5))!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        XCTAssertEqual(
            SpendAnalyticsPanel.spendStatusText(isUpdating: false, loadedAt: loadedAt, now: now, calendar: calendar),
            "Updated 09:05"
        )
    }

    func testSpendStatusTextOlderDayIncludesDate() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let loadedAt = calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 9, minute: 5))!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        XCTAssertEqual(
            SpendAnalyticsPanel.spendStatusText(isUpdating: false, loadedAt: loadedAt, now: now, calendar: calendar),
            "Updated Dec 15 09:05"
        )
    }

    func testSpendBlockAccessibilityLabel() {
        XCTAssertEqual(
            SpendAnalyticsPanel.spendBlockAccessibilityLabel(label: "Today", money: .usd(12), tokens: 1_500_000),
            "Today: $12, 1.5M tokens"
        )
        XCTAssertEqual(
            SpendAnalyticsPanel.spendBlockAccessibilityLabel(label: "All time", money: .usd(3.5), tokens: nil),
            "All time: $3.50"
        )
    }
}
