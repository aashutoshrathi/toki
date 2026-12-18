import XCTest
@testable import Toki

final class AnalyticsUXTests: XCTestCase {
    func testPercentTextRoundsInsteadOfTruncating() {
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0.994), "99%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0.006), "1%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0.5), "50%")
    }

    func testPercentTextKeepsTheEndsHonest() {
        // A nearly exhausted account must not read as fully empty, and a
        // nearly full one must not read as completely full.
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0.004), "<1%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0.999), ">99%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(0), "0%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(1), "100%")
    }

    func testPercentTextClampsOutOfRangeRatios() {
        XCTAssertEqual(SpendAnalyticsPanel.percentText(-0.2), "0%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(1.4), "100%")
    }

    func testPercentTextHandlesNonFiniteRatios() {
        XCTAssertEqual(SpendAnalyticsPanel.percentText(.nan), "0%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(.infinity), "0%")
        XCTAssertEqual(SpendAnalyticsPanel.percentText(-.infinity), "0%")
    }

    func testSessionCostSeriesKeyDistinguishesSameTitleAgents() {
        XCTAssertNotEqual(
            SpendAnalyticsPanel.sessionCostSeriesKey(title: "Fix the build", id: 101),
            SpendAnalyticsPanel.sessionCostSeriesKey(title: "Fix the build", id: 202)
        )
    }

    func testTimeRangeRawValuesAreStableAndLabelsSeparate() {
        XCTAssertEqual(SpendAnalyticsPanel.TimeRange.allCases.map(\.rawValue), ["day", "week", "month", "all"])
        XCTAssertEqual(SpendAnalyticsPanel.TimeRange.allCases.map(\.label), ["24h", "7d", "30d", "All"])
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

    func testSpendStatusTextUsesTheCalendarTimeZone() {
        // 09:05 UTC is 14:35 in Kolkata. The formatter must follow the
        // calendar's zone, not the process default, or this reads 09:05
        // on a UTC machine.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let loadedAt = utc.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 9, minute: 5))!
        let now = utc.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        var kolkata = Calendar(identifier: .gregorian)
        kolkata.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        XCTAssertEqual(
            SpendAnalyticsPanel.spendStatusText(isUpdating: false, loadedAt: loadedAt, now: now, calendar: kolkata),
            "Updated 14:35"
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

    // The hidden-account footnote and empty states count only accounts that
    // would render a row in Analytics if unhidden.
    func testAnalyticsRenderCriteria() {
        func snapshot(
            remainingRatio: Double?,
            menuBarValue: String? = nil,
            isError: Bool = false,
            isAgentDetectionOnly: Bool = false
        ) -> AccountSnapshot {
            AccountSnapshot(
                id: "account",
                name: "Account",
                provider: .claudeCode,
                primary: "",
                subtitle: "",
                remainingRatio: remainingRatio,
                metrics: [],
                isError: isError,
                menuBarValue: menuBarValue,
                isAgentDetectionOnly: isAgentDetectionOnly
            )
        }

        XCTAssertTrue(SpendAnalyticsPanel.rendersQuotaRowInAnalytics(snapshot(remainingRatio: 0.5)))
        XCTAssertTrue(SpendAnalyticsPanel.rendersSpendRowInAnalytics(
            snapshot(remainingRatio: nil, menuBarValue: "$1.20")
        ))
        XCTAssertTrue(SpendAnalyticsPanel.rendersInAnalytics(snapshot(remainingRatio: 0.5)))
        XCTAssertFalse(SpendAnalyticsPanel.rendersInAnalytics(
            snapshot(remainingRatio: 0.5, isError: true)
        ))
        XCTAssertFalse(SpendAnalyticsPanel.rendersInAnalytics(
            snapshot(remainingRatio: nil, isAgentDetectionOnly: true)
        ))
        XCTAssertFalse(SpendAnalyticsPanel.rendersInAnalytics(snapshot(remainingRatio: nil)))
        // A non-finite ratio renders no quota row and must not reach the sort.
        XCTAssertFalse(SpendAnalyticsPanel.rendersQuotaRowInAnalytics(snapshot(remainingRatio: .nan)))
        XCTAssertFalse(SpendAnalyticsPanel.rendersInAnalytics(
            snapshot(remainingRatio: .infinity, menuBarValue: "$1.20")
        ))
    }

    func testHiddenAccountsFootnoteScopesToRows() {
        // Totals, session costs and the heatmap still include hidden
        // accounts' providers, so the footnote must not claim the
        // accounts are absent from Analytics altogether.
        XCTAssertEqual(
            SpendAnalyticsPanel.hiddenAccountsFootnote(count: 1),
            "1 hidden account's rows are not shown; totals still include every provider"
        )
        XCTAssertEqual(
            SpendAnalyticsPanel.hiddenAccountsFootnote(count: 3),
            "3 hidden accounts' rows are not shown; totals still include every provider"
        )
    }

    func testQuotaChartExcludesHiddenAccountHistory() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func entry(accountID: String, ratio: Double) -> UsageHistoryEntry {
            UsageHistoryEntry(
                timestamp: now,
                accountID: accountID,
                accountName: accountID,
                provider: .claudeCode,
                remainingRatio: ratio,
                primary: ""
            )
        }
        let accounts = [
            QuotaChartAccount(id: "visible", name: "Visible", provider: .claudeCode, isError: false),
            QuotaChartAccount(id: "hidden", name: "Hidden", provider: .claudeCode, isError: false, isHidden: true),
        ]
        let points = QuotaChartDataBuilder.points(
            history: [
                entry(accountID: "visible", ratio: 0.8),
                // The hidden sibling must not be remapped onto the sole
                // visible account of the provider.
                entry(accountID: "hidden", ratio: 0.2),
                entry(accountID: "visible", ratio: .nan),
            ],
            accounts: accounts,
            rangeDays: nil,
            now: now
        )
        XCTAssertEqual(points.map(\.accountID), ["visible"])
        XCTAssertEqual(points.map(\.remainingRatio), [0.8])
    }
}
