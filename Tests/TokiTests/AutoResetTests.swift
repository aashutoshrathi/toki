import XCTest
@testable import Toki

final class AutoResetTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let weekEnd = Date(timeIntervalSince1970: 1_800_000_000 + 86_400)

    func testSleepModesUseTheSameExpiryWindow() {
        let expiry = now.addingTimeInterval(600)
        let candidate = ResetExpiryCandidate(expiry: expiry, retryAt: nil)
        let opensAt = now.addingTimeInterval(300)
        let wakesAt = opensAt.addingTimeInterval(-30)

        for mode in ResetSleepMode.allCases {
            let before = ResetExpiryPlan(candidates: [candidate], inFlightExpiries: [], minutes: 5, mode: mode, now: now)
            XCTAssertEqual(before.nextCheck, mode == .scheduleWake ? wakesAt : opensAt)
            XCTAssertEqual(before.scheduledWake, mode == .scheduleWake ? wakesAt : nil)
            XCTAssertNil(before.holdUntil)

            let atWake = ResetExpiryPlan(candidates: [candidate], inFlightExpiries: [], minutes: 5, mode: mode, now: wakesAt)
            XCTAssertEqual(atWake.nextCheck, opensAt)
            XCTAssertNil(atWake.scheduledWake)
            XCTAssertEqual(atWake.holdUntil, mode == .scheduleWake ? expiry : nil)

            let inside = ResetExpiryPlan(candidates: [candidate], inFlightExpiries: [], minutes: 5, mode: mode, now: opensAt)
            XCTAssertEqual(inside.holdUntil, mode == .onWake ? nil : expiry)
        }
    }

    func testSleepPlanKeepsInFlightRedemptionAwakeAndSkipsRetriesAfterExpiry() {
        let expiry = now.addingTimeInterval(120)
        let retry = now.addingTimeInterval(60)
        let pending = ResetExpiryCandidate(expiry: expiry, retryAt: retry)
        let tooLate = ResetExpiryCandidate(expiry: retry, retryAt: retry)
        let plan = ResetExpiryPlan(candidates: [pending, tooLate], inFlightExpiries: [], minutes: 5, mode: .keepAwake, now: now)
        XCTAssertEqual(plan.nextCheck, retry)
        XCTAssertEqual(plan.holdUntil, expiry)

        let redeeming = ResetExpiryPlan(candidates: [], inFlightExpiries: [expiry], minutes: 5, mode: .keepAwake, now: now)
        XCTAssertEqual(redeeming.holdUntil, expiry)

        let done = ResetExpiryPlan(candidates: [pending, tooLate], inFlightExpiries: [expiry], minutes: 5, mode: .keepAwake, now: expiry)
        XCTAssertNil(done.nextCheck)
        XCTAssertNil(done.holdUntil)
    }

    func testWakeTooSoonForHelperStillHasLocalCheck() {
        let wake = now.addingTimeInterval(2)
        let candidate = ResetExpiryCandidate(expiry: wake.addingTimeInterval(330), retryAt: nil)
        let plan = ResetExpiryPlan(candidates: [candidate], inFlightExpiries: [], minutes: 5, mode: .scheduleWake, now: now)
        XCTAssertEqual(plan.nextCheck, wake)
        XCTAssertEqual(plan.scheduledWake, wake)
        XCTAssertFalse(ResetPowerController.canScheduleWake(at: wake, now: now))
    }

    func testSleepPlanningSkipsConsumedAndNonRedeemableGrants() {
        let firstExpiry = now.addingTimeInterval(300)
        let secondExpiry = now.addingTimeInterval(600)
        var account = snapshot(weeklyLeft: 80, credits: 4, expiry: firstExpiry)
        account.resetCreditGrants = [
            ResetGrantItem(id: "spent", redemptionID: "spent", label: nil, kind: .standard, count: 1, expiry: firstExpiry),
            ResetGrantItem(id: "unknown", redemptionID: nil, label: nil, kind: .standard, count: 1, expiry: firstExpiry),
            ResetGrantItem(id: "empty", redemptionID: "empty", label: nil, kind: .standard, count: 0, expiry: firstExpiry),
            ResetGrantItem(id: "next", redemptionID: "next", label: nil, kind: .standard, count: 1, expiry: secondExpiry)
        ]
        let credits = unredeemedExpiringResetCredits(in: account, lastExpiry: firstExpiry, lastGrantID: "spent", now: now)
        XCTAssertEqual(credits.map(\.expiry), [secondExpiry])
    }

    func testExpiryBackoffOnOneGrantDoesNotBlockAnother() throws {
        let nearExpiry = now.addingTimeInterval(120)
        let laterExpiry = now.addingTimeInterval(240)
        var account = snapshot(weeklyLeft: 80, credits: 2, expiry: nearExpiry)
        account.resetCreditGrants = [
            ResetGrantItem(id: "backoff", redemptionID: "backoff", label: nil, kind: .standard, count: 1, expiry: nearExpiry),
            ResetGrantItem(id: "ready", redemptionID: "ready", label: nil, kind: .standard, count: 1, expiry: laterExpiry)
        ]
        let result = try XCTUnwrap(autoRedeemClaim(
            for: account, preferences: claimPreferences(minutes: 5), lastRedeemedWindowEnd: nil, lastRedeemedExpiry: nil,
            blockedTriggers: [], blockedExpiryCredits: [.grant("backoff")], now: now
        ))
        XCTAssertEqual(result.creditID, "ready")
    }

    @MainActor
    func testMultipleUnconfirmedGrantsStayGuardedAcrossRefreshAndRestart() throws {
        let expiry = now.addingTimeInterval(180)
        var account = snapshot(weeklyLeft: 2, credits: 2, expiry: expiry)
        account.resetCreditGrants = ["first", "second"].map { id in
            ResetGrantItem(id: id, redemptionID: id, label: nil, kind: .standard, count: 1, expiry: expiry)
        }
        let store = UsageStore(startsAutomatically: false)
        store.setAutoRedeemGuard(expiry, for: .expiry, accountID: account.id, grantID: "first")
        store.setAutoRedeemGuard(expiry, for: .expiry, accountID: account.id, grantID: "second")
        let restored = UsageStore(startsAutomatically: false)
        restored.usageState = try JSONDecoder.toki.decode(UsageState.self, from: JSONEncoder.toki.encode(store.usageState))
        let blocked = restored.blockedExpiryCredits(accountID: account.id, at: now)
        XCTAssertEqual(blocked, [.grant("first"), .grant("second")])
        XCTAssertNil(autoRedeemClaim(
            for: account, preferences: claimPreferences(weekly: 10, minutes: 5),
            lastRedeemedWindowEnd: nil, lastRedeemedExpiry: expiry, lastRedeemedGrantID: "second",
            blockedTriggers: [], blockedExpiryCredits: blocked, now: now
        ))
        restored.setAutoRedeemGuard(nil, for: .expiry, accountID: account.id, grantID: "second")
        XCTAssertEqual(restored.blockedExpiryCredits(accountID: account.id, at: now), [.grant("first")])
        XCTAssertTrue(restored.blockedExpiryCredits(accountID: "other", at: now).isEmpty)
        XCTAssertTrue(restored.blockedExpiryCredits(accountID: account.id, at: expiry).isEmpty)
    }

    @MainActor
    func testThrottledAccountDelaysTheNextExpiryCheckForAllGrants() throws {
        let store = UsageStore(startsAutomatically: false)
        let start = Date()
        let account = snapshot(weeklyLeft: 80, expiry: start.addingTimeInterval(180))
        store.config = AppConfig(refreshMinutes: nil, accountLabels: nil, accounts: [
            AccountConfig(id: account.id, name: account.name, provider: account.provider)
        ], aiInstructions: nil)
        store.preferences = claimPreferences(minutes: 5)
        store.snapshots = [account]
        let error = ClaudeCodeUsageClient.preflightFailure(HTTPStatusError(statusCode: 429, body: "", retryAfterSeconds: 120))
        store.finishManualReset(accountID: account.id, result: .failure(error))
        store.manualResetPending.remove(account.id)
        store.scheduleExpiringResetCheck(at: start)
        defer { store.expiringResetTimer?.invalidate() }
        let check = try XCTUnwrap(store.expiringResetTimer?.fireDate)
        XCTAssertEqual(check.timeIntervalSince(start), 120, accuracy: 1)
    }

    func testCachedPreflightRetryCanRunAsNetworkComesBack() {
        let expiry = retryClaim(trigger: .expiry, guardDate: now.addingTimeInterval(240))
        XCTAssertEqual(autoRedeemRetries(afterReleasing: expiry, expiryRuleMatches: false, retrySoon: true, now: now)[.expiry], now.addingTimeInterval(15))

        let nearExpiry = retryClaim(trigger: .expiry, guardDate: now.addingTimeInterval(10))
        XCTAssertEqual(autoRedeemRetries(afterReleasing: nearExpiry, expiryRuleMatches: false, retrySoon: true, now: now)[.expiry], now.addingTimeInterval(5))
    }

    func testConnectivityFailureUnwrapsResetNotAttemptedUnderlyingError() {
        let timedOut = URLError(.timedOut)
        let wrappedTimeout = ResetNotAttempted(reason: timedOut.localizedDescription, underlyingError: timedOut)
        XCTAssertTrue(isConnectivityFailure(wrappedTimeout))

        let cancelled = URLError(.cancelled)
        let wrappedCancelled = ResetNotAttempted(reason: cancelled.localizedDescription, underlyingError: cancelled)
        XCTAssertFalse(isConnectivityFailure(wrappedCancelled))

        let rateLimited = HTTPStatusError(statusCode: 429, body: "Too many requests")
        let wrapped429 = ResetNotAttempted(reason: rateLimited.localizedDescription, underlyingError: rateLimited)
        XCTAssertFalse(isConnectivityFailure(wrapped429))
    }

    func testDisabledWakeCleanupRetriesWhileAWakeRemainsApplied() {
        XCTAssertFalse(ResetPowerController.shouldSkipDisabledCleanup(
            schedulingEnabled: true,
            appliedWake: nil,
            attemptedDisabledCleanup: true
        ))
        XCTAssertFalse(ResetPowerController.shouldSkipDisabledCleanup(
            schedulingEnabled: false,
            appliedWake: now.addingTimeInterval(600),
            attemptedDisabledCleanup: true
        ))
        XCTAssertFalse(ResetPowerController.shouldSkipDisabledCleanup(
            schedulingEnabled: false,
            appliedWake: nil,
            attemptedDisabledCleanup: false
        ))
        XCTAssertTrue(ResetPowerController.shouldSkipDisabledCleanup(
            schedulingEnabled: false,
            appliedWake: nil,
            attemptedDisabledCleanup: true
        ))
    }

    @MainActor
    func testWakeQueuesFreshRefreshIfOneIsAlreadyRunning() {
        let store = UsageStore(startsAutomatically: false)
        store.isRefreshing = true
        store.refreshResetsAfterWake()
        XCTAssertFalse(store.refreshAfterCurrent)

        store.preferences.autoResetEnabled = true
        store.refreshResetsAfterWake()
        XCTAssertTrue(store.refreshAfterCurrent)
    }

    func testOlderPreferencesDefaultToCheckingOnWake() throws {
        let old = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"autoResetEnabled":true}"#.utf8))
        XCTAssertEqual(old.autoResetSleepMode, .onWake)

        var next = old
        next.autoResetSleepMode = .scheduleWake
        XCTAssertEqual(try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(next)).autoResetSleepMode, .scheduleWake)
    }

    private func snapshot(
        provider: Provider = .codex,
        weeklyLeft: Int,
        credits: Int = 1,
        expiry: Date? = nil,
        isError: Bool = false,
        weeklyResetAt: Date? = Date(timeIntervalSince1970: 1_800_086_400)
    ) -> AccountSnapshot {
        AccountSnapshot(
            id: "account",
            name: "Account",
            provider: provider,
            codexIdentity: provider == .codex ? "account@example.com" : nil,
            primary: "",
            subtitle: "",
            remainingRatio: nil,
            resetCreditsAvailable: credits,
            resetCreditExpiry: expiry,
            metrics: [],
            isError: isError,
            primaryWindow: RateLimitWindow(label: "5h", percentLeft: 90, resetAt: weekEnd.addingTimeInterval(-86_400)),
            secondaryWindow: RateLimitWindow(label: "7d", percentLeft: weeklyLeft, resetAt: weeklyResetAt)
        )
    }

    func testRedeemsWhenWeeklyLeftIsAtOrBelowTheSetting() {
        XCTAssertTrue(shouldAutoRedeemReset(snapshot(weeklyLeft: 10), weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertTrue(shouldAutoRedeemReset(snapshot(provider: .claudeCode, weeklyLeft: 4), weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
    }

    func testWaitsWhileWeeklyLeftIsAboveTheSetting() {
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(weeklyLeft: 11), weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
    }

    func testOnlyTheWeeklyWindowCounts() {
        var low5h = snapshot(weeklyLeft: 80)
        low5h.primaryWindow?.percentLeft = 0
        XCTAssertFalse(shouldAutoRedeemReset(low5h, weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
    }

    func testNeedsABankedReset() {
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(weeklyLeft: 2, credits: 0), weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
    }

    func testSkipsErroredAndUnsupportedProviders() {
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(weeklyLeft: 2, isError: true), weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(provider: .grok, weeklyLeft: 2), weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
    }

    func testCodexWithoutIdentityCannotRedeem() {
        var missingIdentity = snapshot(weeklyLeft: 2)
        missingIdentity.codexIdentity = nil

        XCTAssertFalse(shouldAutoRedeemReset(missingIdentity, weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertFalse(shouldRedeemExpiringReset(missingIdentity, minutesBeforeExpiry: 5, lastRedeemedExpiry: nil, now: now))
    }

    private func expiring(
        _ snapshot: AccountSnapshot,
        within minutes: Int,
        lastRedeemedExpiry: Date? = nil,
        lastRedeemedGrantID: String? = nil
    ) -> Bool {
        shouldRedeemExpiringReset(
            snapshot,
            minutesBeforeExpiry: minutes,
            lastRedeemedExpiry: lastRedeemedExpiry,
            lastRedeemedGrantID: lastRedeemedGrantID,
            now: now
        )
    }

    func testRedeemsAResetAboutToExpire() {
        XCTAssertTrue(expiring(snapshot(weeklyLeft: 80, expiry: now.addingTimeInterval(4 * 60)), within: 5))
        XCTAssertTrue(expiring(snapshot(weeklyLeft: 80, expiry: now.addingTimeInterval(5 * 60)), within: 5))
    }

    func testLeavesAResetThatIsNotAboutToExpire() {
        XCTAssertFalse(expiring(snapshot(weeklyLeft: 80, expiry: now.addingTimeInterval(6 * 60)), within: 5))
        XCTAssertFalse(expiring(snapshot(weeklyLeft: 80, expiry: nil), within: 5))
    }

    func testIgnoresAResetThatHasAlreadyExpired() {
        XCTAssertFalse(expiring(snapshot(weeklyLeft: 80, expiry: now.addingTimeInterval(-1)), within: 5))
    }

    func testExpiryNeedsABankedResetOnASupportedProvider() {
        let soon = now.addingTimeInterval(60)
        XCTAssertFalse(expiring(snapshot(weeklyLeft: 80, credits: 0, expiry: soon), within: 5))
        XCTAssertFalse(expiring(snapshot(provider: .grok, weeklyLeft: 80, expiry: soon), within: 5))
        XCTAssertFalse(expiring(snapshot(weeklyLeft: 80, expiry: soon, isError: true), within: 5))
    }

    func testRedeemsEachExpiringResetOnce() {
        let soon = now.addingTimeInterval(60)
        let account = snapshot(weeklyLeft: 80, expiry: soon)
        XCTAssertFalse(expiring(account, within: 5, lastRedeemedExpiry: soon))
        XCTAssertTrue(expiring(account, within: 5, lastRedeemedExpiry: soon.addingTimeInterval(-86_400)))
    }

    private func preferences(enabled: Bool, percentLeft: Int?, minimumHoursRemaining: Int = 1) -> AppPreferences {
        var preferences = AppPreferences()
        preferences.autoResetEnabled = enabled
        preferences.autoResetWeeklyPercentLeft = percentLeft
        preferences.autoResetWeeklyMinHoursRemaining = minimumHoursRemaining
        return preferences
    }

    func testMarkerSitsWhereTheSettingLeavesThatMuchLeft() throws {
        let account = snapshot(weeklyLeft: 60)
        let weekly = try XCTUnwrap(account.secondaryWindow)
        XCTAssertEqual(autoResetMarkerRatio(for: weekly, in: account, preferences: preferences(enabled: true, percentLeft: 1)), 0.99)
        XCTAssertEqual(autoResetMarkerRatio(for: weekly, in: account, preferences: preferences(enabled: true, percentLeft: 0)), 1)
    }

    func testMarkerOnlyOnTheWeeklyBar() throws {
        let account = snapshot(weeklyLeft: 60)
        let session = try XCTUnwrap(account.primaryWindow)
        let fable = RateLimitWindow(label: "Fable 5 7d", percentLeft: 40, resetAt: weekEnd)
        XCTAssertNil(autoResetMarkerRatio(for: session, in: account, preferences: preferences(enabled: true, percentLeft: 10)))
        XCTAssertNil(autoResetMarkerRatio(for: fable, in: account, preferences: preferences(enabled: true, percentLeft: 10)))
    }

    func testNoMarkerUntilTheSettingIsOnAndFilledIn() throws {
        let account = snapshot(weeklyLeft: 60)
        let weekly = try XCTUnwrap(account.secondaryWindow)
        XCTAssertNil(autoResetMarkerRatio(for: weekly, in: account, preferences: preferences(enabled: false, percentLeft: 10)))
        XCTAssertNil(autoResetMarkerRatio(for: weekly, in: account, preferences: preferences(enabled: true, percentLeft: nil)))

        let withoutResetTime = snapshot(weeklyLeft: 60, weeklyResetAt: nil)
        let weeklyWithoutResetTime = try XCTUnwrap(withoutResetTime.secondaryWindow)
        XCTAssertEqual(autoResetMarkerRatio(for: weeklyWithoutResetTime, in: withoutResetTime, preferences: preferences(enabled: true, percentLeft: 10)), 0.9)
        XCTAssertNil(autoResetMarkerRatio(for: weekly, in: account, preferences: preferences(enabled: true, percentLeft: -1)))
        XCTAssertNil(autoResetMarkerRatio(for: weekly, in: account, preferences: preferences(enabled: true, percentLeft: 100)))
        XCTAssertNil(autoResetMarkerRatio(for: weekly, in: account, preferences: preferences(enabled: true, percentLeft: 10, minimumHoursRemaining: 0)))
        XCTAssertNil(autoResetMarkerRatio(for: weekly, in: account, preferences: preferences(enabled: true, percentLeft: 10, minimumHoursRemaining: 169)))
    }

    func testNoMarkerForProvidersWithoutResets() throws {
        let account = snapshot(provider: .grok, weeklyLeft: 60)
        let weekly = try XCTUnwrap(account.secondaryWindow)
        XCTAssertNil(autoResetMarkerRatio(for: weekly, in: account, preferences: preferences(enabled: true, percentLeft: 10)))
    }

    func testRedeemsOncePerWeeklyWindow() {
        let low = snapshot(weeklyLeft: 2)
        XCTAssertFalse(shouldAutoRedeemReset(low, weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: weekEnd, now: now))
        XCTAssertFalse(shouldAutoRedeemReset(low, weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: weekEnd.addingTimeInterval(-30), now: now))
        XCTAssertTrue(shouldAutoRedeemReset(low, weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: weekEnd.addingTimeInterval(-7 * 86_400), now: now))
    }

    func testWeeklyResetMustBeStrictlyMoreThanConfiguredHoursAway() {
        XCTAssertFalse(shouldAutoRedeemReset(
            snapshot(weeklyLeft: 10, weeklyResetAt: now.addingTimeInterval(24 * 3_600)),
            weeklyPercentLeft: 10,
            minimumHoursRemaining: 24,
            lastRedeemedWindowEnd: nil,
            now: now
        ))
        XCTAssertTrue(shouldAutoRedeemReset(
            snapshot(weeklyLeft: 10, weeklyResetAt: now.addingTimeInterval(24 * 3_600 + 1)),
            weeklyPercentLeft: 10,
            minimumHoursRemaining: 24,
            lastRedeemedWindowEnd: nil,
            now: now
        ))
        XCTAssertFalse(shouldAutoRedeemReset(
            snapshot(weeklyLeft: 10, weeklyResetAt: now.addingTimeInterval(24 * 3_600 - 1)),
            weeklyPercentLeft: 10,
            minimumHoursRemaining: 24,
            lastRedeemedWindowEnd: nil,
            now: now
        ))
    }

    func testWeeklyResetRequiresAValidFutureResetTimeAndSettings() {
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(weeklyLeft: 10, weeklyResetAt: nil), weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(weeklyLeft: 10, weeklyResetAt: now.addingTimeInterval(-1)), weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(weeklyLeft: 10), weeklyPercentLeft: 10, minimumHoursRemaining: 0, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(weeklyLeft: 10), weeklyPercentLeft: 10, minimumHoursRemaining: 169, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(weeklyLeft: 10), weeklyPercentLeft: 10, minimumHoursRemaining: Int.max, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(weeklyLeft: 10), weeklyPercentLeft: -1, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertFalse(shouldAutoRedeemReset(snapshot(weeklyLeft: 10), weeklyPercentLeft: 100, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
    }

    func testWeeklyWindowIsPickedFromAnyWindowList() {
        let session = RateLimitWindow(label: "5h", percentLeft: 90)
        let weekly = RateLimitWindow(label: "7d", percentLeft: 40, resetAt: weekEnd)
        XCTAssertEqual(weeklyQuotaWindow(among: [session, weekly]), weekly)
        XCTAssertEqual(weeklyQuotaWindow(among: [weekly, session]), weekly)
        XCTAssertNil(weeklyQuotaWindow(among: [session]))
        XCTAssertNil(weeklyQuotaWindow(among: []))
    }

    private func holds(_ condition: AutoRedeemCondition, weekly: RateLimitWindow? = nil, expiry: Date? = nil) -> Bool {
        autoRedeemConditionHolds(condition, weeklyWindow: weekly, soonestExpiry: expiry, now: now)
    }

    func testWeeklyConditionHoldsWhileLiveWeeklyIsAtOrBelowTheSetting() {
        XCTAssertTrue(holds(.weeklyAtOrBelow(10, minimumHoursRemaining: 1), weekly: RateLimitWindow(label: "7d", percentLeft: 10, resetAt: weekEnd)))
        XCTAssertTrue(holds(.weeklyAtOrBelow(10, minimumHoursRemaining: 1), weekly: RateLimitWindow(label: "7d", percentLeft: 3, resetAt: weekEnd)))
    }

    func testWeeklyConditionFailsOnceLiveWeeklyRecovers() {
        XCTAssertFalse(holds(.weeklyAtOrBelow(10, minimumHoursRemaining: 1), weekly: RateLimitWindow(label: "7d", percentLeft: 11, resetAt: weekEnd)))
    }

    func testWeeklyConditionFailsWithoutAWeeklyWindow() {
        XCTAssertFalse(holds(.weeklyAtOrBelow(10, minimumHoursRemaining: 1)))
    }

    func testWeeklyConditionRejectsMissingElapsedAndBoundaryResetTimes() {
        let condition = AutoRedeemCondition.weeklyAtOrBelow(10, minimumHoursRemaining: 1)
        XCTAssertFalse(holds(condition, weekly: RateLimitWindow(label: "7d", percentLeft: 4)))
        XCTAssertFalse(holds(condition, weekly: RateLimitWindow(label: "7d", percentLeft: 4, resetAt: now)))
        XCTAssertFalse(holds(condition, weekly: RateLimitWindow(label: "7d", percentLeft: 4, resetAt: now.addingTimeInterval(3_600))))
        XCTAssertTrue(holds(condition, weekly: RateLimitWindow(label: "7d", percentLeft: 4, resetAt: now.addingTimeInterval(3_601))))
    }

    func testWeeklyConditionRechecksWhenTimeAdvancesOrResetAtChanges() {
        let condition = AutoRedeemCondition.weeklyAtOrBelow(10, minimumHoursRemaining: 1)
        let liveWindow = RateLimitWindow(label: "7d", percentLeft: 4, resetAt: now.addingTimeInterval(7_200))
        XCTAssertTrue(autoRedeemConditionHolds(condition, weeklyWindow: liveWindow, soonestExpiry: nil, now: now))
        XCTAssertFalse(autoRedeemConditionHolds(condition, weeklyWindow: liveWindow, soonestExpiry: nil, now: now.addingTimeInterval(3_600)))

        let movedWindow = RateLimitWindow(label: "7d", percentLeft: 4, resetAt: now.addingTimeInterval(1_800))
        XCTAssertFalse(autoRedeemConditionHolds(condition, weeklyWindow: movedWindow, soonestExpiry: nil, now: now))
    }

    func testWeeklyConditionRejectsInvalidHoursAndPercentages() {
        let weekly = RateLimitWindow(label: "7d", percentLeft: 10, resetAt: weekEnd)
        XCTAssertFalse(holds(.weeklyAtOrBelow(10, minimumHoursRemaining: 0), weekly: weekly))
        XCTAssertFalse(holds(.weeklyAtOrBelow(10, minimumHoursRemaining: 169), weekly: weekly))
        XCTAssertFalse(holds(.weeklyAtOrBelow(10, minimumHoursRemaining: Int.max), weekly: weekly))
        XCTAssertFalse(holds(.weeklyAtOrBelow(-1, minimumHoursRemaining: 1), weekly: weekly))
        XCTAssertFalse(holds(.weeklyAtOrBelow(100, minimumHoursRemaining: 1), weekly: weekly))
    }

    func testWeeklyConditionSupportsPercentageBoundaries() {
        XCTAssertTrue(holds(.weeklyAtOrBelow(0, minimumHoursRemaining: 1), weekly: RateLimitWindow(label: "7d", percentLeft: 0, resetAt: weekEnd)))
        XCTAssertTrue(holds(.weeklyAtOrBelow(99, minimumHoursRemaining: 1), weekly: RateLimitWindow(label: "7d", percentLeft: 99, resetAt: weekEnd)))
    }

    func testExpiryConditionHoldsUntilTheDeadline() {
        let deadline = now.addingTimeInterval(5 * 60)
        XCTAssertTrue(holds(.expiringBy(deadline), expiry: now.addingTimeInterval(60)))
        XCTAssertTrue(holds(.expiringBy(deadline), expiry: deadline))
    }

    func testExpiryConditionFailsWhenTheLiveExpiryMovedPastTheDeadline() {
        let deadline = now.addingTimeInterval(5 * 60)
        XCTAssertFalse(holds(.expiringBy(deadline), expiry: deadline.addingTimeInterval(1)))
    }

    func testExpiryConditionFailsForAnExpiredReset() {
        let deadline = now.addingTimeInterval(5 * 60)
        XCTAssertFalse(holds(.expiringBy(deadline), expiry: now))
        XCTAssertFalse(holds(.expiringBy(deadline), expiry: now.addingTimeInterval(-60)))
    }

    func testExpiryConditionFailsWithoutALiveExpiry() {
        XCTAssertFalse(holds(.expiringBy(now.addingTimeInterval(5 * 60))))
    }

    private func claimPreferences(enabled: Bool = true, weekly: Int? = nil, hours: Int = 1, minutes: Int? = nil) -> AppPreferences {
        var preferences = AppPreferences()
        preferences.autoResetEnabled = enabled
        preferences.autoResetWeeklyPercentLeft = weekly
        preferences.autoResetWeeklyMinHoursRemaining = hours
        preferences.autoResetMinutesBeforeExpiry = minutes
        return preferences
    }

    private func claim(
        _ snapshot: AccountSnapshot,
        preferences: AppPreferences,
        lastRedeemedWindowEnd: Date? = nil,
        lastRedeemedExpiry: Date? = nil,
        lastRedeemedGrantID: String? = nil
    ) -> AutoRedeemClaim? {
        autoRedeemClaim(
            for: snapshot,
            preferences: preferences,
            lastRedeemedWindowEnd: lastRedeemedWindowEnd,
            lastRedeemedExpiry: lastRedeemedExpiry,
            lastRedeemedGrantID: lastRedeemedGrantID,
            blockedTriggers: [],
            now: now
        )
    }

    private func claim(
        _ snapshot: AccountSnapshot,
        preferences: AppPreferences,
        blockedTriggers: Set<AutoRedeemClaim.Trigger>
    ) -> AutoRedeemClaim? {
        autoRedeemClaim(
            for: snapshot,
            preferences: preferences,
            lastRedeemedWindowEnd: nil,
            lastRedeemedExpiry: nil,
            blockedTriggers: blockedTriggers,
            now: now
        )
    }

    func testWeeklyClaimCarriesTheConditionTheGuardAndTheReason() throws {
        let result = try XCTUnwrap(claim(snapshot(weeklyLeft: 4), preferences: claimPreferences(weekly: 10)))
        XCTAssertEqual(result.trigger, .weekly)
        XCTAssertEqual(result.condition, .weeklyAtOrBelow(10, minimumHoursRemaining: 1, expectedWindowEnd: weekEnd))
        XCTAssertEqual(result.guardDate, weekEnd)
        XCTAssertEqual(result.detail, "Weekly quota was at 4% left, at or below your 10% setting, with more than 1h before the natural weekly reset.")
    }

    func testExpiryClaimCarriesTheDeadlineTheGuardAndTheReason() throws {
        let expiry = now.addingTimeInterval(4 * 60)
        let result = try XCTUnwrap(claim(snapshot(weeklyLeft: 80, expiry: expiry), preferences: claimPreferences(minutes: 5)))
        XCTAssertEqual(result.trigger, .expiry)
        XCTAssertEqual(result.condition, .expiringBy(now.addingTimeInterval(5 * 60)))
        XCTAssertEqual(result.guardDate, expiry)
        XCTAssertTrue(result.detail.hasPrefix("A banked reset was about to expire (in "))
        XCTAssertTrue(result.detail.hasSuffix("), within your 5-minute setting."))
    }

    func testNoClaimWhenAutoResetIsOff() {
        let preferences = claimPreferences(enabled: false, weekly: 10, minutes: 5)
        XCTAssertNil(claim(snapshot(weeklyLeft: 4, expiry: weekEnd.addingTimeInterval(60)), preferences: preferences))
    }

    func testNoClaimWhenNeitherTriggerMatches() {
        XCTAssertNil(claim(snapshot(weeklyLeft: 80, expiry: weekEnd.addingTimeInterval(3_600)), preferences: claimPreferences(weekly: 10, minutes: 5)))
        XCTAssertNil(claim(snapshot(weeklyLeft: 4), preferences: claimPreferences()))
    }

    func testInvalidWeeklyConfigDoesNotRunButExpiryRemainsIndependent() throws {
        let expiry = now.addingTimeInterval(60)
        XCTAssertNil(claim(snapshot(weeklyLeft: 4), preferences: claimPreferences(weekly: 10, hours: 0)))
        let result = try XCTUnwrap(claim(snapshot(weeklyLeft: 4, expiry: expiry), preferences: claimPreferences(weekly: 10, hours: 0, minutes: 5)))
        XCTAssertEqual(result.trigger, .expiry)
    }

    func testPercentageOnlyPreferencesUseTheDefault12HourWeeklyGuard() throws {
        let preferences = try JSONDecoder.toki.decode(
            AppPreferences.self,
            from: Data(#"{"autoResetEnabled":true,"autoResetWeeklyPercentLeft":10}"#.utf8)
        )
        XCTAssertEqual(preferences.autoResetWeeklyMinHoursRemaining, 12)

        let beyondGuard = try XCTUnwrap(claim(
            snapshot(weeklyLeft: 4, weeklyResetAt: now.addingTimeInterval(12 * 3_600 + 1)),
            preferences: preferences
        ))
        XCTAssertEqual(beyondGuard.trigger, .weekly)
        XCTAssertNil(claim(
            snapshot(weeklyLeft: 4, weeklyResetAt: now.addingTimeInterval(12 * 3_600)),
            preferences: preferences
        ))
    }

    func testNoClaimWhileTheTriggerIsGuarded() {
        let expiry = now.addingTimeInterval(60)
        let account = snapshot(weeklyLeft: 4, expiry: expiry)
        XCTAssertNil(claim(account, preferences: claimPreferences(weekly: 10), lastRedeemedWindowEnd: weekEnd))
        XCTAssertNil(claim(account, preferences: claimPreferences(minutes: 5), lastRedeemedExpiry: expiry))
    }

    func testAGuardedWeeklyTriggerDoesNotBlockTheExpiryTrigger() throws {
        let expiry = now.addingTimeInterval(60)
        let result = try XCTUnwrap(claim(
            snapshot(weeklyLeft: 4, expiry: expiry),
            preferences: claimPreferences(weekly: 10, minutes: 5),
            lastRedeemedWindowEnd: weekEnd
        ))
        XCTAssertEqual(result.trigger, .expiry)
    }

    func testABlockedWeeklyTriggerStillLetsTheExpiryTriggerClaim() throws {
        let account = snapshot(weeklyLeft: 4, expiry: now.addingTimeInterval(60))
        let result = try XCTUnwrap(claim(account, preferences: claimPreferences(weekly: 10, minutes: 5), blockedTriggers: [.weekly]))
        XCTAssertEqual(result.trigger, .expiry)
    }

    func testABlockedExpiryTriggerStillLetsTheWeeklyTriggerClaim() throws {
        let account = snapshot(weeklyLeft: 4, expiry: now.addingTimeInterval(60))
        let result = try XCTUnwrap(claim(account, preferences: claimPreferences(weekly: 10, minutes: 5), blockedTriggers: [.expiry]))
        XCTAssertEqual(result.trigger, .weekly)
    }

    func testNoClaimWhenBothTriggersAreBlocked() {
        let account = snapshot(weeklyLeft: 4, expiry: now.addingTimeInterval(60))
        XCTAssertNil(claim(account, preferences: claimPreferences(weekly: 10, minutes: 5), blockedTriggers: [.weekly, .expiry]))
    }

    func testWeeklyWinsWhenBothTriggersMatch() throws {
        let account = snapshot(weeklyLeft: 4, expiry: now.addingTimeInterval(60))
        let result = try XCTUnwrap(claim(account, preferences: claimPreferences(weekly: 10, minutes: 5)))
        XCTAssertEqual(result.trigger, .weekly)
    }

    func testExpiryWinsWhenWeeklyTimeGateBlocksForClaudeAndCodex() throws {
        for provider in [Provider.claudeCode, .codex] {
            for hoursUntilReset in [12 * 3_600, 12 * 3_600 - 1] {
                let result = try XCTUnwrap(claim(
                    snapshot(
                        provider: provider,
                        weeklyLeft: 4,
                        expiry: now.addingTimeInterval(60),
                        weeklyResetAt: now.addingTimeInterval(TimeInterval(hoursUntilReset))
                    ),
                    preferences: claimPreferences(weekly: 10, hours: 12, minutes: 5)
                ))
                XCTAssertEqual(result.trigger, .expiry)
            }
        }
    }

    func testAnExpiryReadBackAFractionOffStillCountsAsGuarded() {
        let expiry = now.addingTimeInterval(60.4)
        let account = snapshot(weeklyLeft: 80, expiry: expiry)
        XCTAssertFalse(expiring(account, within: 5, lastRedeemedExpiry: now.addingTimeInterval(60)))
        XCTAssertTrue(expiring(account, within: 5, lastRedeemedExpiry: now.addingTimeInterval(58)))
    }

    func testOutcomesThatSpendNothingAreRecognised() {
        for outcome in ["nothingToReset", "noCredit", "not_limited", "cooldown", "ineligible", "unavailable"] {
            XCTAssertTrue(resetOutcomeSpentNothing(outcome), outcome)
        }
        for outcome in ["reset", "already_used", "alreadyRedeemed", "somethingNew"] {
            XCTAssertFalse(resetOutcomeSpentNothing(outcome), outcome)
        }
    }

    private func guardUpdate(trigger: AutoRedeemClaim.Trigger, guardDate: Date, outcome: String, spent: Date?) -> AutoRedeemGuardUpdate {
        let claim = AutoRedeemClaim(
            trigger: trigger,
            condition: .expiringBy(guardDate),
            guardDate: guardDate,
            detail: ""
        )
        return autoRedeemGuardUpdate(for: claim, redeemed: RedeemedReset(outcome: outcome, creditExpiry: spent))
    }

    func testAnOutcomeThatSpentNothingReleasesTheGuard() {
        let expiry = now.addingTimeInterval(60)
        XCTAssertEqual(guardUpdate(trigger: .expiry, guardDate: expiry, outcome: "cooldown", spent: expiry), .release)
        XCTAssertEqual(guardUpdate(trigger: .weekly, guardDate: weekEnd, outcome: "nothingToReset", spent: nil), .release)
    }

    func testAnExpiryClaimMovesTheGuardToTheCreditThatWasSpent() {
        let expiry = now.addingTimeInterval(60)
        let spent = now.addingTimeInterval(3_600)
        XCTAssertEqual(guardUpdate(trigger: .expiry, guardDate: expiry, outcome: "reset", spent: spent), .move(to: spent))
        XCTAssertEqual(guardUpdate(trigger: .expiry, guardDate: expiry, outcome: "already_used", spent: spent), .move(to: spent))
    }

    func testTheGuardStaysWhenTheSameCreditWasSpent() {
        let expiry = now.addingTimeInterval(60)
        XCTAssertEqual(guardUpdate(trigger: .expiry, guardDate: expiry, outcome: "reset", spent: expiry.addingTimeInterval(0.4)), .keep)
        XCTAssertEqual(guardUpdate(trigger: .expiry, guardDate: expiry, outcome: "reset", spent: expiry.addingTimeInterval(1)), .move(to: expiry.addingTimeInterval(1)))
    }

    func testTheGuardStaysWhenTheSpentCreditIsUnknown() {
        XCTAssertEqual(guardUpdate(trigger: .expiry, guardDate: now.addingTimeInterval(60), outcome: "reset", spent: nil), .keep)
    }

    func testAWeeklyClaimKeepsItsGuardWhateverCreditWasSpent() {
        XCTAssertEqual(guardUpdate(trigger: .weekly, guardDate: weekEnd, outcome: "reset", spent: now.addingTimeInterval(3_600)), .keep)
    }

    private func retryClaim(trigger: AutoRedeemClaim.Trigger, guardDate: Date) -> AutoRedeemClaim {
        AutoRedeemClaim(trigger: trigger, condition: .expiringBy(guardDate), guardDate: guardDate, detail: "")
    }

    func testAWeeklyRetryWaitsTenMinutes() {
        let claim = retryClaim(trigger: .weekly, guardDate: weekEnd)
        XCTAssertEqual(autoRedeemRetryAfter(for: claim, now: now), now.addingTimeInterval(10 * 60))
    }

    func testAnExpiryRetryWaitsTenMinutesWhenTheExpiryIsFarAway() {
        let claim = retryClaim(trigger: .expiry, guardDate: now.addingTimeInterval(3_600))
        XCTAssertEqual(autoRedeemRetryAfter(for: claim, now: now), now.addingTimeInterval(10 * 60))
    }

    func testAnExpiryRetryLandsAMinuteBeforeTheExpiry() {
        let claim = retryClaim(trigger: .expiry, guardDate: now.addingTimeInterval(5 * 60))
        XCTAssertEqual(autoRedeemRetryAfter(for: claim, now: now), now.addingTimeInterval(4 * 60))
    }

    func testAnExpiryRetryCloseToTheExpiryLandsHalfwayThere() {
        let soon = retryClaim(trigger: .expiry, guardDate: now.addingTimeInterval(30))
        let laterButClose = retryClaim(trigger: .expiry, guardDate: now.addingTimeInterval(100))
        XCTAssertEqual(autoRedeemRetryAfter(for: soon, now: now), now.addingTimeInterval(15))
        XCTAssertEqual(autoRedeemRetryAfter(for: laterButClose, now: now), now.addingTimeInterval(50))
    }

    func testAnExpiryRetryWithRoomForAMinuteLandsAMinuteBeforeTheExpiry() {
        let claim = retryClaim(trigger: .expiry, guardDate: now.addingTimeInterval(150))
        XCTAssertEqual(autoRedeemRetryAfter(for: claim, now: now), now.addingTimeInterval(90))
    }

    func testAnExpiryRetryNeverComesSoonerThanFiveSeconds() {
        let claim = retryClaim(trigger: .expiry, guardDate: now.addingTimeInterval(6))
        XCTAssertEqual(autoRedeemRetryAfter(for: claim, now: now), now.addingTimeInterval(5))
    }

    func testReleasingAWeeklyClaimBlocksTheWeeklyRuleAndRunsAMatchingExpiryRuleNext() {
        let weekly = retryClaim(trigger: .weekly, guardDate: weekEnd)
        let retries = autoRedeemRetries(afterReleasing: weekly, expiryRuleMatches: true, now: now)
        XCTAssertEqual(retries, [
            .weekly: autoRedeemRetryAfter(for: weekly, now: now),
            .expiry: now.addingTimeInterval(1)
        ])
    }

    func testReleasingAWeeklyClaimWithoutAnExpiryMatchOnlyBlocksTheWeeklyRule() {
        let weekly = retryClaim(trigger: .weekly, guardDate: weekEnd)
        let retries = autoRedeemRetries(afterReleasing: weekly, expiryRuleMatches: false, now: now)
        XCTAssertEqual(retries, [.weekly: autoRedeemRetryAfter(for: weekly, now: now)])
    }

    func testReleasingAnExpiryClaimRetriesTheExpiryRule() {
        let expiry = retryClaim(trigger: .expiry, guardDate: now.addingTimeInterval(3_600))
        let retries = autoRedeemRetries(afterReleasing: expiry, expiryRuleMatches: false, now: now)
        XCTAssertEqual(retries, [.expiry: autoRedeemRetryAfter(for: expiry, now: now)])
    }

    func testAReleasedWeeklyClaimHandsOverToTheExpiryRuleBeforeTheResetExpires() throws {
        for (minutes, secondsLeft) in [(1, 30.0), (1, 60.0), (5, 180.0)] {
            let expiresAt = now.addingTimeInterval(secondsLeft)
            let account = snapshot(weeklyLeft: 4, expiry: expiresAt)
            let preferences = claimPreferences(weekly: 10, minutes: minutes)
            let weekly = try XCTUnwrap(claim(account, preferences: preferences))
            XCTAssertEqual(weekly.trigger, .weekly)
            let expiryMatches = claim(account, preferences: preferences, blockedTriggers: [.weekly]) != nil

            let retries = autoRedeemRetries(afterReleasing: weekly, expiryRuleMatches: expiryMatches, now: now)
            let wakeUp = try XCTUnwrap(retries[.expiry])
            let blocked = Set(retries.filter { $0.value > wakeUp }.map(\.key))
            let next = try XCTUnwrap(autoRedeemClaim(
                for: account,
                preferences: preferences,
                lastRedeemedWindowEnd: nil,
                lastRedeemedExpiry: nil,
                blockedTriggers: blocked,
                now: wakeUp
            ))
            XCTAssertEqual(next.trigger, .expiry)
            XCTAssertLessThan(wakeUp, expiresAt)

            let afterFailedExpiry = autoRedeemRetries(afterReleasing: next, expiryRuleMatches: false, now: wakeUp)
            XCTAssertLessThan(try XCTUnwrap(afterFailedExpiry[.expiry]), expiresAt)
        }
    }

    func testClaudeAutoResetWeeklyPicksStandardOverFable() throws {
        var account = snapshot(provider: .claudeCode, weeklyLeft: 4)
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .fable, count: 2, expiry: now.addingTimeInterval(86400), grantID: "fable-grant", requiresLimit: false, atLimit: false, clears: ["seven_day_fable_5"]),
            ResetCreditGroup(kind: .standard, count: 1, expiry: now.addingTimeInterval(86400 * 2), grantID: "standard-grant", requiresLimit: false, atLimit: false, clears: ["five_hour", "seven_day"])
        ]

        let result = try XCTUnwrap(claim(account, preferences: claimPreferences(weekly: 10)))
        XCTAssertEqual(result.trigger, .weekly)
        XCTAssertEqual(result.creditID, "standard-grant")
    }

    func testClaudeAutoResetWeeklySkipsWhenOnlyFableIsAvailable() {
        var account = snapshot(provider: .claudeCode, weeklyLeft: 4)
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .fable, count: 2, expiry: now.addingTimeInterval(86400), grantID: "fable-grant", requiresLimit: false, atLimit: false, clears: ["seven_day_fable_5"])
        ]

        XCTAssertFalse(shouldAutoRedeemReset(account, weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertNil(claim(account, preferences: claimPreferences(weekly: 10)))
    }

    func testClaudeAutoResetWeeklySkipsStandardCreditWithoutSevenDayClear() {
        var account = snapshot(provider: .claudeCode, weeklyLeft: 4)
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .standard, count: 1, expiry: now.addingTimeInterval(86400), grantID: "five-hour-only", requiresLimit: false, atLimit: false, clears: ["five_hour"])
        ]

        XCTAssertFalse(shouldAutoRedeemReset(account, weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
        XCTAssertNil(claim(account, preferences: claimPreferences(weekly: 10)))
    }

    func testClaudeAutoResetExpiryPicksExpiringFableEvenWhenStandardHasLaterExpiry() throws {
        var account = snapshot(provider: .claudeCode, weeklyLeft: 80)
        let fableExpiry = now.addingTimeInterval(4 * 60)
        let standardExpiry = now.addingTimeInterval(86400)
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .standard, count: 1, expiry: standardExpiry, grantID: "standard-later", requiresLimit: false, atLimit: false, clears: ["five_hour", "seven_day"]),
            ResetCreditGroup(kind: .fable, count: 1, expiry: fableExpiry, grantID: "fable-expiring", requiresLimit: false, atLimit: false, clears: ["seven_day_fable_5"])
        ]

        let result = try XCTUnwrap(claim(account, preferences: claimPreferences(minutes: 5)))
        XCTAssertEqual(result.trigger, .expiry)
        XCTAssertEqual(result.creditID, "fable-expiring")
        XCTAssertEqual(result.guardDate, fableExpiry)
    }

    func testClaudeAutoResetExpiryPicksExpiringStandardEvenWhenFableHasLaterExpiry() throws {
        var account = snapshot(provider: .claudeCode, weeklyLeft: 80)
        let standardExpiry = now.addingTimeInterval(3 * 60)
        let fableExpiry = now.addingTimeInterval(86400)
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .standard, count: 1, expiry: standardExpiry, grantID: "standard-expiring", requiresLimit: false, atLimit: false, clears: ["five_hour", "seven_day"]),
            ResetCreditGroup(kind: .fable, count: 1, expiry: fableExpiry, grantID: "fable-later", requiresLimit: false, atLimit: false, clears: ["seven_day_fable_5"])
        ]

        let result = try XCTUnwrap(claim(account, preferences: claimPreferences(minutes: 5)))
        XCTAssertEqual(result.trigger, .expiry)
        XCTAssertEqual(result.creditID, "standard-expiring")
        XCTAssertEqual(result.guardDate, standardExpiry)
    }

    func testClaudeAutoResetExpiryTieBreakPrefersFableWhenFableQuotaIsLower() throws {
        var account = snapshot(provider: .claudeCode, weeklyLeft: 50)
        account.modelWindows = [
            RateLimitWindow(label: "Claude Fable 5", percentLeft: 20, resetAt: now.addingTimeInterval(86400))
        ]
        let sameExpiry = now.addingTimeInterval(3 * 60)
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .standard, count: 1, expiry: sameExpiry, grantID: "standard-tie", requiresLimit: false, atLimit: false, clears: ["five_hour", "seven_day"]),
            ResetCreditGroup(kind: .fable, count: 1, expiry: sameExpiry, grantID: "fable-tie", requiresLimit: false, atLimit: false, clears: ["seven_day_fable_5"])
        ]

        let result = try XCTUnwrap(claim(account, preferences: claimPreferences(minutes: 5)))
        XCTAssertEqual(result.trigger, .expiry)
        XCTAssertEqual(result.creditID, "fable-tie")
    }

    func testClaudeAutoResetExpiryTieBreakPrefersStandardWhenWeeklyQuotaIsLower() throws {
        var account = snapshot(provider: .claudeCode, weeklyLeft: 20)
        account.modelWindows = [
            RateLimitWindow(label: "Claude Fable 5", percentLeft: 90, resetAt: now.addingTimeInterval(86400))
        ]
        let sameExpiry = now.addingTimeInterval(3 * 60)
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .standard, count: 1, expiry: sameExpiry, grantID: "standard-tie", requiresLimit: false, atLimit: false, clears: ["five_hour", "seven_day"]),
            ResetCreditGroup(kind: .fable, count: 1, expiry: sameExpiry, grantID: "fable-tie", requiresLimit: false, atLimit: false, clears: ["seven_day_fable_5"])
        ]

        let result = try XCTUnwrap(claim(account, preferences: claimPreferences(minutes: 5)))
        XCTAssertEqual(result.trigger, .expiry)
        XCTAssertEqual(result.creditID, "standard-tie")
    }

    func testCodexAutoResetUsesLegacyPathWithoutCreditID() throws {
        var account = snapshot(provider: .codex, weeklyLeft: 5)
        account.resetCreditsAvailable = 2
        account.resetCreditExpiry = now.addingTimeInterval(3 * 60)
        account.resetCreditGroups = []

        let result = try XCTUnwrap(claim(account, preferences: claimPreferences(weekly: 10)))
        XCTAssertEqual(result.trigger, .weekly)
        XCTAssertNil(result.creditID)
    }

    func testClaudeAutoResetWeeklyRequiresExactSevenDayClear() throws {
        var account = snapshot(provider: .claudeCode, weeklyLeft: 5)

        // Only Fable-specific clear
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .standard, count: 1, expiry: nil, grantID: "g1", requiresLimit: false, atLimit: false, clears: ["seven_day_fable_5"])
        ]
        XCTAssertNil(bestWeeklyResetGroup(in: account))
        XCTAssertFalse(shouldAutoRedeemReset(account, weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))

        // Empty clear
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .standard, count: 1, expiry: nil, grantID: "g1", requiresLimit: false, atLimit: false, clears: [])
        ]
        XCTAssertNil(bestWeeklyResetGroup(in: account))
        XCTAssertFalse(shouldAutoRedeemReset(account, weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))

        // Valid seven_day clear
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .standard, count: 1, expiry: nil, grantID: "g1", requiresLimit: false, atLimit: false, clears: ["five_hour", "seven_day"])
        ]
        XCTAssertNotNil(bestWeeklyResetGroup(in: account))
        XCTAssertTrue(shouldAutoRedeemReset(account, weeklyPercentLeft: 10, minimumHoursRemaining: 1, lastRedeemedWindowEnd: nil, now: now))
    }

    func testClaudeAutoResetExpiryAllowsSameExpiryWithDifferentGrantID() throws {
        let sameExpiry = now.addingTimeInterval(3 * 60)
        var account = snapshot(provider: .claudeCode, weeklyLeft: 80)
        account.resetCreditGroups = [
            ResetCreditGroup(kind: .standard, count: 1, expiry: sameExpiry, grantID: "grant-next", requiresLimit: false, atLimit: false, clears: ["seven_day"])
        ]

        // If last redeemed was a DIFFERENT grant with the same expiry timestamp, it is eligible!
        XCTAssertTrue(expiring(account, within: 5, lastRedeemedExpiry: sameExpiry, lastRedeemedGrantID: "grant-previous"))

        // If last redeemed was the SAME grant, it is suppressed
        XCTAssertFalse(expiring(account, within: 5, lastRedeemedExpiry: sameExpiry, lastRedeemedGrantID: "grant-next"))
    }

    func testCodexExpiryDoesNotReplaceAnIDlessSelectionWithAGuardedCredit() throws {
        let guardedExpiry = now.addingTimeInterval(120)
        let unknownExpiry = now.addingTimeInterval(180)
        let parsed = CodexRateLimits(json: ["rateLimitResetCredits": [
            "availableCount": 2,
            "credits": [
                ["id": "guarded", "expiresAt": guardedExpiry.timeIntervalSince1970],
                ["expiresAt": unknownExpiry.timeIntervalSince1970]
            ]
        ]])
        var account = snapshot(provider: .codex, weeklyLeft: 80, credits: 2, expiry: guardedExpiry)
        account.resetCreditGrants = parsed.resetCreditGrants
        XCTAssertNil(claim(account, preferences: claimPreferences(minutes: 5),
                           lastRedeemedExpiry: guardedExpiry, lastRedeemedGrantID: "guarded"))
        XCTAssertFalse(expiring(account, within: 5, lastRedeemedExpiry: guardedExpiry,
                                lastRedeemedGrantID: "guarded"))

        account.resetCreditGrants[1].redemptionID = "next-credit"
        let next = try XCTUnwrap(claim(account, preferences: claimPreferences(minutes: 5),
                                      lastRedeemedExpiry: guardedExpiry, lastRedeemedGrantID: "guarded"))
        XCTAssertEqual(next.creditID, "next-credit")
        XCTAssertEqual(next.guardDate, unknownExpiry)
    }

    func testCodexExpiryRequiresIdentityForDetailedCredits() {
        let expiry = now.addingTimeInterval(120)
        var account = snapshot(provider: .codex, weeklyLeft: 80, credits: 1, expiry: expiry)
        for id: String? in [nil, ""] {
            account.resetCreditGrants = [ResetGrantItem(
                id: "display-only", redemptionID: id, label: nil, kind: .standard, count: 1, expiry: expiry
            )]
            XCTAssertNil(claim(account, preferences: claimPreferences(minutes: 5)))
        }
    }

    func testCodexAutoResetExpiryDistinguishesSameExpiryCreditIDs() throws {
        let sameExpiry = now.addingTimeInterval(3 * 60)
        var account = snapshot(provider: .codex, weeklyLeft: 80, credits: 2, expiry: sameExpiry)
        account.resetCreditGrants = [
            ResetGrantItem(id: "first", redemptionID: "credit-first", label: "First", kind: .standard, count: 1, expiry: sameExpiry, isNext: true),
            ResetGrantItem(id: "second", redemptionID: "credit-second", label: "Second", kind: .standard, count: 1, expiry: sameExpiry)
        ]

        XCTAssertTrue(expiring(account, within: 5, lastRedeemedExpiry: sameExpiry, lastRedeemedGrantID: "credit-first"))
        XCTAssertTrue(expiring(account, within: 5, lastRedeemedExpiry: sameExpiry, lastRedeemedGrantID: "credit-other"))
        let next = try XCTUnwrap(claim(account, preferences: claimPreferences(minutes: 5), lastRedeemedExpiry: sameExpiry, lastRedeemedGrantID: "credit-first"))
        XCTAssertEqual(next.creditID, "credit-second")
        let first = try XCTUnwrap(claim(account, preferences: claimPreferences(minutes: 5)))
        XCTAssertEqual(first.creditID, "credit-first")
    }

    func testAutoRedeemConditionHoldsWeeklyWindowEndDrift() {
        let weekly = RateLimitWindow(label: "7d", percentLeft: 5, resetAt: now.addingTimeInterval(24 * 3600))
        let expectedEnd = weekly.resetAt!

        // Window end matches expected
        XCTAssertTrue(autoRedeemConditionHolds(
            .weeklyAtOrBelow(10, minimumHoursRemaining: 1, expectedWindowEnd: expectedEnd),
            weeklyWindow: weekly,
            soonestExpiry: nil,
            now: now
        ))

        // Window end moved by 10 minutes (within 1h tolerance) -> still holds
        XCTAssertTrue(autoRedeemConditionHolds(
            .weeklyAtOrBelow(10, minimumHoursRemaining: 1, expectedWindowEnd: expectedEnd.addingTimeInterval(600)),
            weeklyWindow: weekly,
            soonestExpiry: nil,
            now: now
        ))

        // Window end moved by 3 hours (beyond 1h tolerance) -> fails
        XCTAssertFalse(autoRedeemConditionHolds(
            .weeklyAtOrBelow(10, minimumHoursRemaining: 1, expectedWindowEnd: expectedEnd.addingTimeInterval(3 * 3600)),
            weeklyWindow: weekly,
            soonestExpiry: nil,
            now: now
        ))
    }
}
