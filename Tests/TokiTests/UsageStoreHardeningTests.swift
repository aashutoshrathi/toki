import XCTest
@testable import Toki

@MainActor
final class UsageStoreHardeningTests: XCTestCase {
    private func store() -> UsageStore {
        UsageStore(startsAutomatically: false)
    }

    func testLocalOnlyActivationDoesNotUnlockKeychainReads() {
        let store = store()
        store.config = AppConfig(refreshMinutes: nil, accountLabels: nil, accounts: [], aiInstructions: nil)
        store.setNeedsOnboarding(false)
        XCTAssertFalse(store.allowsKeychainReads)
    }

    func testAKeychainBackedClaudeAccountUnlocksKeychainReads() {
        let store = store()
        var account = AccountConfig(id: "claude-code", name: "Claude Code", provider: .claudeCode)
        account.claudeKeychainBacked = true
        store.config = AppConfig(
            refreshMinutes: nil,
            accountLabels: nil,
            accounts: [account],
            aiInstructions: nil
        )
        XCTAssertTrue(store.allowsKeychainReads)
    }

    func testAFileOnlyClaudeAccountDoesNotUnlockKeychainReads() {
        let store = store()
        var account = AccountConfig(id: "claude-code", name: "Claude Code", provider: .claudeCode)
        account.claudeKeychainBacked = false
        store.config = AppConfig(
            refreshMinutes: nil,
            accountLabels: nil,
            accounts: [account],
            aiInstructions: nil
        )
        XCTAssertFalse(store.allowsKeychainReads)
    }

    func testExplicitApprovalUnlocksKeychainReads() {
        let store = store()
        var preferences = store.preferences
        preferences.keychainReadsApproved = true
        store.preferences = preferences
        XCTAssertTrue(store.allowsKeychainReads)
    }

    func testDNDRecordsWithoutSpendingTheDeliveryCooldown() {
        let store = store()
        var preferences = store.preferences
        preferences.notificationsEnabled = true
        preferences.dndEnabled = true
        preferences.notificationCooldownMinutes = 30
        store.preferences = preferences

        store.notifyOrRecord(
            key: "lowQuota:claude-1",
            kind: .lowQuota,
            title: "Claude is low",
            detail: "5% left",
            at: Date()
        )

        XCTAssertEqual(store.usageState.events.count, 1)
        XCTAssertNil(store.usageState.eventLastRecordedAt["lowQuota:claude-1"])
        XCTAssertNotNil(store.usageState.eventLastRecordedAt["dnd:lowQuota:claude-1"])
    }

    func testClaudeExpiryIsRecordedOnceAndKeepsAccountDetailsOffTheLockScreen() throws {
        let store = store()
        store.preferences.notificationsEnabled = false
        let expired = AccountSnapshot(
            id: "claude-1", name: "private-name", provider: .claudeCode,
            primary: "Sign-in expired", subtitle: "private-email", remainingRatio: nil,
            metrics: [], isError: true, isSignInExpired: true
        )
        let date = Date()
        store.evaluateEventsAndNotifications(for: [expired], previous: [], at: date)
        store.evaluateEventsAndNotifications(for: [expired], previous: [expired], at: date.addingTimeInterval(86400))
        XCTAssertEqual(store.usageState.events.count, 1)
        let event = try XCTUnwrap(store.usageState.events.first)
        XCTAssertFalse(event.deliveredNotification)
        XCTAssertTrue(event.detail.contains("/status"))
        XCTAssertFalse((event.title + event.detail).contains("private-"))
    }

    func testManualResetBlocksAutoRedeemUntilAFreshRefresh() {
        let store = store()
        var preferences = store.preferences
        preferences.autoResetEnabled = true
        preferences.autoResetWeeklyPercentLeft = 10
        preferences.autoResetWeeklyMinHoursRemaining = 24
        store.preferences = preferences

        let now = Date()
        let snapshot = AccountSnapshot(
            id: "claude-1-a@b.com",
            name: "Claude",
            provider: .claudeCode,
            primary: "5% left",
            subtitle: "",
            remainingRatio: 0.05,
            resetCreditsAvailable: 1,
            resetCreditGroups: [ResetCreditGroup(
                kind: .standard,
                count: 1,
                expiry: now.addingTimeInterval(48 * 3600),
                grantID: "grant-1",
                clears: ["seven_day"]
            )],
            metrics: [],
            primaryWindow: RateLimitWindow(
                label: "7d",
                percentLeft: 5,
                resetHint: nil,
                resetAt: now.addingTimeInterval(72 * 3600)
            )
        )
        store.snapshots = [snapshot]
        store.manualResetPending.insert(snapshot.id)

        store.autoRedeemResets(in: [snapshot], at: now)

        XCTAssertFalse(store.resettingAccountIDs.contains(snapshot.id))
    }

    func testFirstLowReadingAlertsAndLoadingRowsDoNotRepeatIt() {
        let store = store()
        var preferences = store.preferences
        preferences.lowQuotaThreshold = 0.2
        preferences.notificationsEnabled = false
        store.preferences = preferences

        let low = AccountSnapshot(
            id: "claude-1",
            name: "Claude",
            provider: .claudeCode,
            primary: "5% left",
            subtitle: "",
            remainingRatio: 0.05,
            metrics: []
        )
        let loading = AccountSnapshot(
            id: "claude-1",
            name: "Claude",
            provider: .claudeCode,
            primary: "Loading",
            subtitle: "",
            remainingRatio: nil,
            metrics: []
        )

        // The first successful reading is a real crossing even though the previous row was
        // a loading placeholder.
        store.evaluateEventsAndNotifications(for: [low], previous: [loading], at: Date())
        XCTAssertEqual(store.usageState.events.count, 1)

        // A later loading row must not look like a recovery and re-fire the same alert.
        store.clearEvents()
        store.evaluateEventsAndNotifications(
            for: [low],
            previous: [loading],
            at: Date().addingTimeInterval(60)
        )
        XCTAssertTrue(store.usageState.events.isEmpty)
    }
}
