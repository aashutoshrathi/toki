import Foundation
import XCTest
@testable import Toki

final class ResetConfirmationPresentationTests: XCTestCase {
    func testCodexGroupedGrantExpandsWithoutRepeatingExpiry() {
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let grant = ResetGrantItem(
            id: "codex-reset",
            label: "Full reset (Monthly)",
            kind: .standard,
            count: 3,
            expiry: expiry,
            isNext: true
        )

        let items = resetGrantPresentationItems(provider: .codex, grants: [grant])

        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items.map(\.count), [1, 1, 1])
        XCTAssertEqual(items[0].expiry, expiry)
        XCTAssertNil(items[1].expiry)
        XCTAssertNil(items[2].expiry)
        XCTAssertTrue(items[0].isNext)
        XCTAssertFalse(items[1].isNext)
        XCTAssertFalse(items[2].isNext)
    }

    func testIndividualCodexCreditsKeepTheirOwnDatesAndIDs() {
        let dates = [1_900_000_000.0, 1_900_086_400.0, 1_900_604_800.0].map(Date.init(timeIntervalSince1970:))
        let grants = dates.enumerated().map { index, expiry in
            ResetGrantItem(id: "row-\(index)", redemptionID: "credit-\(index)",
                           label: "Credit \(index + 1)", kind: .standard, count: 1,
                           expiry: expiry, isNext: index == 0)
        }
        let items = resetGrantPresentationItems(provider: .codex, grants: grants)
        XCTAssertEqual(items, grants)
        XCTAssertEqual(Set(items.map(\.id)).count, 3)
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d HH:mm"
        for item in items {
            XCTAssertTrue(resetGrantExpiryText(for: item.expiry, provider: .codex)
                .contains(formatter.string(from: item.expiry!)))
        }
    }

    func testClaudeGroupedGrantKeepsGroupedPresentation() {
        let grant = ResetGrantItem(
            id: "std-grant",
            label: "Standard Reset",
            kind: .standard,
            count: 2,
            isNext: true
        )

        let items = resetGrantPresentationItems(provider: .claudeCode, grants: [grant])

        XCTAssertEqual(items, [grant])
    }

    func testCodexUnknownExpiryIsExplicit() {
        XCTAssertEqual(resetGrantExpiryText(for: nil, provider: .codex), "Not provided")
    }
}
