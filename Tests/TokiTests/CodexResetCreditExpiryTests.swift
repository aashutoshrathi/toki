import Foundation
import XCTest
@testable import Toki

final class CodexResetCreditExpiryTests: XCTestCase {
    // MARK: - CodexRateLimits parsing

    func testCreditExpiryParsedFromCreditsArray() {
        let expirySeconds = Date().addingTimeInterval(3 * 24 * 3600).timeIntervalSince1970
        let rateLimits: [String: Any] = [
            "rateLimitResetCredits": [
                "availableCount": 1,
                "credits": [
                    [
                        "id": "credit-1",
                        "resetType": "codexRateLimits",
                        "status": "available",
                        "grantedAt": Date().addingTimeInterval(-86400).timeIntervalSince1970,
                        "expiresAt": expirySeconds,
                        "title": "Full reset (Monthly)",
                        "description": nil
                    ]
                ]
            ]
        ]

        let parsed = CodexRateLimits(json: rateLimits)

        XCTAssertEqual(parsed.resetCreditsAvailable, 1)
        XCTAssertEqual(parsed.resetCreditExpiry?.timeIntervalSince1970 ?? 0, expirySeconds, accuracy: 1)
    }

    func testCreditExpiryNullMeansNoExpiry() {
        let rateLimits: [String: Any] = [
            "rateLimitResetCredits": [
                "availableCount": 1,
                "credits": [
                    [
                        "id": "credit-1",
                        "resetType": "codexRateLimits",
                        "status": "available",
                        "grantedAt": Date().addingTimeInterval(-86400).timeIntervalSince1970,
                        "expiresAt": NSNull(),
                        "title": nil,
                        "description": nil
                    ]
                ]
            ]
        ]

        let parsed = CodexRateLimits(json: rateLimits)

        XCTAssertEqual(parsed.resetCreditsAvailable, 1)
        XCTAssertNil(parsed.resetCreditExpiry)
        XCTAssertNil(parsed.soonestExpiringCreditID)
    }

    func testCreditExpiryAbsentWhenOnlyCountKnown() {
        // The backend may return only availableCount without the credits detail array.
        let rateLimits: [String: Any] = [
            "rateLimitResetCredits": [
                "availableCount": 2
            ]
        ]

        let parsed = CodexRateLimits(json: rateLimits)

        XCTAssertEqual(parsed.resetCreditsAvailable, 2)
        XCTAssertNil(parsed.resetCreditExpiry)
    }

    func testSoonestExpiryWinsAcrossMultipleCredits() {
        let soon = Date().addingTimeInterval(2 * 3600).timeIntervalSince1970
        let later = Date().addingTimeInterval(7 * 24 * 3600).timeIntervalSince1970
        let rateLimits: [String: Any] = [
            "rateLimitResetCredits": [
                "availableCount": 2,
                "credits": [
                    [
                        "id": "credit-weekly",
                        "resetType": "codexRateLimits",
                        "status": "available",
                        "grantedAt": Date().addingTimeInterval(-86400).timeIntervalSince1970,
                        "expiresAt": later,
                        "title": "Full reset (Weekly)",
                        "description": nil
                    ],
                    [
                        "id": "credit-monthly",
                        "resetType": "codexRateLimits",
                        "status": "available",
                        "grantedAt": Date().addingTimeInterval(-86400).timeIntervalSince1970,
                        "expiresAt": soon,
                        "title": "Full reset (Monthly)",
                        "description": nil
                    ]
                ]
            ]
        ]

        let parsed = CodexRateLimits(json: rateLimits)

        XCTAssertEqual(parsed.resetCreditsAvailable, 2)
        XCTAssertEqual(parsed.resetCreditExpiry?.timeIntervalSince1970 ?? 0, soon, accuracy: 1)
        XCTAssertEqual(parsed.soonestExpiringCreditID, "credit-monthly")
    }

    func testCreditDetailsBecomeIndividuallySortedGrantRows() {
        let soon = 2_000_000_100.0
        let tied = 2_000_000_200.0
        let parsed = CodexRateLimits(json: [
            "rateLimitResetCredits": [
                "availableCount": 3,
                "credits": [
                    ["id": "later", "status": "available", "expiresAt": tied, "title": "Later"],
                    ["id": "soon", "status": "available", "expiresAt": soon, "title": "Soon"],
                    ["id": "never", "status": "available", "expiresAt": NSNull(), "title": "Unknown"]
                ]
            ]
        ])

        XCTAssertEqual(parsed.resetCreditGrants.map(\.id), ["soon", "later", "never"])
        XCTAssertEqual(parsed.resetCreditGrants.map(\.redemptionID), ["soon", "later", "never"])
        XCTAssertEqual(parsed.resetCreditGrants.map(\.title), ["Soon", "Later", "Unknown"])
        XCTAssertEqual(parsed.resetCreditGrants.map(\.count), [1, 1, 1])
        XCTAssertEqual(parsed.resetCreditGrants.map { $0.expiry?.timeIntervalSince1970 }, [soon, tied, nil])
        XCTAssertEqual(parsed.resetCreditExpiry?.timeIntervalSince1970, soon)
        XCTAssertEqual(parsed.soonestExpiringCreditID, "soon")
    }

    func testPartialCreditDetailsFillOnlyMissingCreditsWithoutCloningExpiry() {
        let expiry = 2_000_000_100.0
        let parsed = CodexRateLimits(json: [
            "rateLimitResetCredits": [
                "availableCount": 3,
                "credits": [["id": "known", "status": "available", "expiresAt": expiry, "title": "Known"]]
            ]
        ])

        XCTAssertEqual(parsed.resetCreditGrants.count, 3)
        XCTAssertEqual(parsed.resetCreditGrants[0].redemptionID, "known")
        XCTAssertEqual(parsed.resetCreditGrants.dropFirst().map(\.redemptionID), [nil, nil])
        XCTAssertEqual(parsed.resetCreditGrants.dropFirst().map(\.expiry), [nil, nil])
        XCTAssertEqual(parsed.resetCreditGrants.map(\.count), [1, 1, 1])
    }

    func testUnavailableAndDuplicateCreditDetailsDoNotCreateDuplicateRealRows() {
        let parsed = CodexRateLimits(json: [
            "rateLimitResetCredits": [
                "availableCount": 2,
                "credits": [
                    ["id": "redeemed", "status": "redeemed", "expiresAt": 2_000_000_000.0],
                    ["id": "live", "status": "available", "expiresAt": 2_000_000_300.0],
                    ["id": "live", "status": "available", "expiresAt": 2_000_100_000.0]
                ]
            ]
        ])

        XCTAssertEqual(parsed.resetCreditGrants.count, 2)
        XCTAssertEqual(parsed.resetCreditGrants[0].redemptionID, "live")
        XCTAssertNil(parsed.resetCreditGrants[1].redemptionID)
        XCTAssertEqual(parsed.resetCreditGrants[1].expiry, nil)
    }

    func testMalformedCountAndExpiryDoNotLeakInvalidState() {
        let parsed = CodexRateLimits(json: [
            "rateLimitResetCredits": [
                "availableCount": -1,
                "credits": [[
                    "id": "invalid-date",
                    "status": "available",
                    "expiresAt": Double.greatestFiniteMagnitude
                ]]
            ]
        ])

        XCTAssertEqual(parsed.resetCreditsAvailable, 0)
        XCTAssertTrue(parsed.resetCreditGrants.isEmpty)
        XCTAssertNil(parsed.resetCreditExpiry)

        let invalidDate = CodexRateLimits(json: [
            "rateLimitResetCredits": [
                "availableCount": 1,
                "credits": [["id": "invalid-date", "expiresAt": Double.greatestFiniteMagnitude]]
            ]
        ])
        XCTAssertEqual(invalidDate.resetCreditGrants.count, 1)
        XCTAssertNil(invalidDate.resetCreditGrants.first?.expiry)

        let hugeCount = CodexRateLimits(json: [
            "rateLimitResetCredits": ["availableCount": Double.greatestFiniteMagnitude]
        ])
        XCTAssertEqual(hugeCount.resetCreditGrants.count, 10_000)
    }

    func testSyntheticDetailIDsAvoidRealIDCollisions() {
        let parsed = CodexRateLimits(json: [
            "rateLimitResetCredits": [
                "availableCount": 2,
                "credits": [
                    ["id": "codex-synthetic-detail-2", "status": "available", "expiresAt": NSNull()],
                    ["status": "available", "expiresAt": NSNull()]
                ]
            ]
        ])

        XCTAssertEqual(parsed.resetCreditGrants.count, 2)
        XCTAssertEqual(parsed.resetCreditGrants[0].id, "codex-synthetic-detail-2")
        XCTAssertNotEqual(parsed.resetCreditGrants[0].id, parsed.resetCreditGrants[1].id)
    }

    func testNoCreditsMeansNoExpiryOrMetric() {
        let rateLimits: [String: Any] = [
            "rateLimitResetCredits": [
                "availableCount": 0,
                "credits": []
            ]
        ]

        let parsed = CodexRateLimits(json: rateLimits)

        XCTAssertEqual(parsed.resetCreditsAvailable, 0)
        XCTAssertNil(parsed.resetCreditExpiry)
        XCTAssertFalse(parsed.metrics.contains(where: { $0.label == "Resets" }))
    }

    // MARK: - Metric line includes expiry

    func testResetsMetricIncludesExpiryWhenAvailable() {
        let expirySeconds = Date().addingTimeInterval(3 * 24 * 3600).timeIntervalSince1970
        let rateLimits: [String: Any] = [
            "rateLimitResetCredits": [
                "availableCount": 1,
                "credits": [
                    [
                        "id": "credit-1",
                        "resetType": "codexRateLimits",
                        "status": "available",
                        "grantedAt": Date().addingTimeInterval(-86400).timeIntervalSince1970,
                        "expiresAt": expirySeconds,
                        "title": nil,
                        "description": nil
                    ]
                ]
            ]
        ]

        let parsed = CodexRateLimits(json: rateLimits)

        let resetsMetric = parsed.metrics.first(where: { $0.label == "Resets" })
        XCTAssertNotNil(resetsMetric)
        XCTAssertTrue(resetsMetric?.value.hasPrefix("1 available · expires ") ?? false)
    }

    func testResetsMetricOmitsExpiryWhenNull() {
        let rateLimits: [String: Any] = [
            "rateLimitResetCredits": [
                "availableCount": 1,
                "credits": [
                    [
                        "id": "credit-1",
                        "resetType": "codexRateLimits",
                        "status": "available",
                        "grantedAt": Date().addingTimeInterval(-86400).timeIntervalSince1970,
                        "expiresAt": NSNull(),
                        "title": nil,
                        "description": nil
                    ]
                ]
            ]
        ]

        let parsed = CodexRateLimits(json: rateLimits)

        let resetsMetric = parsed.metrics.first(where: { $0.label == "Resets" })
        XCTAssertNotNil(resetsMetric)
        XCTAssertEqual(resetsMetric?.value, "1 available")
    }

    // MARK: - End-to-end through CodexUsageClient.snapshot

    func testSnapshotCarriesExpiryThroughToAccountSnapshot() throws {
        let expirySeconds = Date().addingTimeInterval(5 * 24 * 3600).timeIntervalSince1970
        let account = AccountConfig(id: "codex", name: "Codex", provider: .codex)
        var payload = CodexAppServerPayload()
        payload.rateLimits = [
            "rateLimits": [
                "primary": ["usedPercent": 25.0, "windowDurationMins": 300.0]
            ],
            "rateLimitResetCredits": [
                "availableCount": 1,
                "credits": [
                    [
                        "id": "credit-1",
                        "resetType": "codexRateLimits",
                        "status": "available",
                        "grantedAt": Date().addingTimeInterval(-86400).timeIntervalSince1970,
                        "expiresAt": expirySeconds,
                        "title": nil,
                        "description": nil
                    ]
                ]
            ]
        ]

        let snapshot = try CodexUsageClient(account: account).snapshot(from: payload)

        XCTAssertEqual(snapshot.resetCreditsAvailable, 1)
        XCTAssertEqual(snapshot.resetCreditExpiry?.timeIntervalSince1970 ?? 0, expirySeconds, accuracy: 1)
        XCTAssertEqual(snapshot.resetCreditGrants.map(\.redemptionID), ["credit-1"])
        XCTAssertEqual(snapshot.resetCreditGrants.map(\.label), [nil])
        XCTAssertEqual(snapshot.resetCreditGrants.map(\.count), [1])
    }
}
