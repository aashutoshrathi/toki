import XCTest
@testable import Toki

/// The Analytics tab is destroyed and recreated on every tab switch, so its
/// spend totals are cached in the store and revalidated behind the stale
/// copy. These tests pin the decision logic and the store behaviour around
/// it: stale served immediately, one load at a time, no rescan inside the
/// freshness window, and a new local provider forcing revalidation.
final class LocalSpendCachePolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func decision(
        hasCached: Bool = true,
        loadedAgo: TimeInterval? = 10,
        loaded: Set<Provider> = [.pi],
        requested: Set<Provider> = [.pi],
        isLoading: Bool = false
    ) -> LocalSpendRevalidation {
        LocalSpendCachePolicy.decision(
            hasCached: hasCached,
            loadedAt: loadedAgo.map { now.addingTimeInterval(-$0) },
            loadedProviders: loaded,
            requestedProviders: requested,
            isLoading: isLoading,
            now: now
        )
    }

    func testNoCacheLoadsInitially() {
        XCTAssertEqual(decision(hasCached: false, loadedAgo: nil, loaded: []), .loadInitial)
    }

    func testFreshCacheIsServedWithoutRescanning() {
        XCTAssertEqual(decision(loadedAgo: LocalSpendCachePolicy.freshnessTTL - 1), .serveFresh)
    }

    func testStaleCacheRevalidates() {
        XCTAssertEqual(decision(loadedAgo: LocalSpendCachePolicy.freshnessTTL), .revalidate)
        XCTAssertEqual(decision(loadedAgo: nil), .revalidate)
    }

    func testInFlightLoadCoalesces() {
        XCTAssertEqual(decision(hasCached: false, loadedAgo: nil, loaded: [], isLoading: true), .coalesce)
        XCTAssertEqual(decision(loadedAgo: 3_600, isLoading: true), .coalesce)
    }

    func testNewLocalProviderRevalidatesEvenWhenFresh() {
        XCTAssertEqual(
            decision(loadedAgo: 1, loaded: [.pi], requested: [.pi, .openCode]),
            .revalidate
        )
    }

    func testRemovedProviderDoesNotForceReload() {
        // The panel filters the cached snapshot to providers still present,
        // so a disappearance is served fresh and cleaned up at the next TTL.
        XCTAssertEqual(
            decision(loadedAgo: 1, loaded: [.pi, .openCode], requested: [.pi]),
            .serveFresh
        )
    }
}

@MainActor
final class LocalSpendStoreCacheTests: XCTestCase {
    /// Counts loads and hands back a distinguishable snapshot per call, with
    /// an optional delay so tests can observe the stale copy mid-revalidation.
    /// Main-actor isolated: the store's loader closure is @MainActor, and a
    /// nonisolated async `load` would send this non-Sendable class off the
    /// main actor to mutate `calls` while the test reads it.
    @MainActor
    private final class FakeLoader {
        var calls = 0
        var requestedProviders: [Set<Provider>] = []
        var delay: Duration = .zero
        var returnsEmpty = false
        /// Requested providers whose scan "fails": omitted from the result,
        /// as a throwing aggregate is omitted by the real loader.
        var failingProviders: Set<Provider> = []

        func load(_ providers: Set<Provider>) async -> LocalSpendSnapshot {
            calls += 1
            requestedProviders.append(providers)
            if delay != .zero {
                try? await Task.sleep(for: delay)
            }
            guard !returnsEmpty else { return LocalSpendSnapshot() }
            var snapshot = LocalSpendSnapshot()
            if providers.contains(.pi), !failingProviders.contains(.pi) {
                var pi = PiUsageClient.Totals()
                pi.todayCost = Double(calls)
                pi.allTimeCost = Double(calls)
                snapshot.pi = pi
            }
            if providers.contains(.openCode), !failingProviders.contains(.openCode) {
                var openCode = OpenCodeUsageClient.Totals()
                openCode.todayCost = Double(calls * 10)
                openCode.allTimeCost = Double(calls * 10)
                snapshot.openCode = openCode
            }
            return snapshot
        }
    }

    private func snapshot(provider: Provider) -> AccountSnapshot {
        AccountSnapshot(
            id: "\(provider.rawValue)-1",
            name: provider.displayName,
            provider: provider,
            primary: "",
            subtitle: "",
            remainingRatio: nil,
            metrics: []
        )
    }

    private func makeStore(loader: FakeLoader) -> UsageStore {
        let store = UsageStore(
            localSpendLoader: { providers in await loader.load(providers) },
            startsAutomatically: false
        )
        store.snapshots = [snapshot(provider: .pi)]
        return store
    }

    private func settle() async {
        // The store's load runs in an unstructured task; give it room to land.
        try? await Task.sleep(for: .milliseconds(200))
    }

    func testFirstOpenLoadsAndSecondOpenInsideTTLDoesNotRescan() async {
        let loader = FakeLoader()
        let store = makeStore(loader: loader)
        let start = Date()

        store.refreshLocalSpend(now: start)
        await settle()
        XCTAssertEqual(loader.calls, 1)
        XCTAssertEqual(store.localSpendSnapshot?.pi?.todayCost, 1)
        XCTAssertFalse(store.isLoadingLocalSpend)

        store.refreshLocalSpend(now: start.addingTimeInterval(30))
        await settle()
        XCTAssertEqual(loader.calls, 1, "rapid tab switching must not rescan the local stores")
    }

    func testStaleTotalsStayVisibleWhileRevalidating() async {
        let loader = FakeLoader()
        let store = makeStore(loader: loader)
        let start = Date()
        store.refreshLocalSpend(now: start)
        await settle()
        XCTAssertEqual(store.localSpendSnapshot?.pi?.todayCost, 1)

        loader.delay = .milliseconds(300)
        store.refreshLocalSpend(now: start.addingTimeInterval(120))
        // Mid-revalidation the stale copy is still what the panel renders.
        XCTAssertTrue(store.isLoadingLocalSpend)
        XCTAssertEqual(store.localSpendSnapshot?.pi?.todayCost, 1)

        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(loader.calls, 2)
        XCTAssertEqual(store.localSpendSnapshot?.pi?.todayCost, 2)
        XCTAssertFalse(store.isLoadingLocalSpend)
    }

    func testConcurrentOpensCoalesceIntoOneLoad() async {
        let loader = FakeLoader()
        loader.delay = .milliseconds(200)
        let store = makeStore(loader: loader)

        store.refreshLocalSpend()
        store.refreshLocalSpend()
        store.refreshLocalSpend()
        try? await Task.sleep(for: .milliseconds(450))

        XCTAssertEqual(loader.calls, 1)
    }

    func testNewLocalProviderForcesRevalidationInsideTTL() async {
        let loader = FakeLoader()
        let store = makeStore(loader: loader)
        let start = Date()
        store.refreshLocalSpend(now: start)
        await settle()
        XCTAssertEqual(loader.calls, 1)

        store.snapshots.append(snapshot(provider: .openCode))
        store.refreshLocalSpend(now: start.addingTimeInterval(10))
        await settle()

        XCTAssertEqual(loader.calls, 2)
        XCTAssertEqual(loader.requestedProviders.last, [.pi, .openCode])
    }

    func testCompleteFailureKeepsStaleTotalsAndRetriesNextOpen() async {
        let loader = FakeLoader()
        let store = makeStore(loader: loader)
        let start = Date()
        store.refreshLocalSpend(now: start)
        await settle()
        XCTAssertEqual(store.localSpendSnapshot?.pi?.todayCost, 1)

        loader.returnsEmpty = true
        store.refreshLocalSpend(now: start.addingTimeInterval(120))
        await settle()
        XCTAssertEqual(loader.calls, 2)
        XCTAssertEqual(
            store.localSpendSnapshot?.pi?.todayCost, 1,
            "a scan that read nothing must not blank the tab"
        )

        // The failed revalidation did not stamp the cache fresh.
        loader.returnsEmpty = false
        store.refreshLocalSpend(now: start.addingTimeInterval(130))
        await settle()
        XCTAssertEqual(loader.calls, 3)
        XCTAssertEqual(store.localSpendSnapshot?.pi?.todayCost, 3)
    }

    func testPartialFailureKeepsCachedProviderAndRetriesNextOpen() async {
        let loader = FakeLoader()
        let store = makeStore(loader: loader)
        store.snapshots.append(snapshot(provider: .openCode))
        let start = Date()
        store.refreshLocalSpend(now: start)
        await settle()
        XCTAssertEqual(store.localSpendSnapshot?.pi?.todayCost, 1)
        XCTAssertEqual(store.localSpendSnapshot?.openCode?.todayCost, 10)
        XCTAssertEqual(store.localSpendLoadedAt, start)

        // Pi's store becomes unreadable while OpenCode still scans: Pi's
        // cached totals must stay in the aggregate, OpenCode's must update,
        // and the merged copy must not be stamped fresh.
        loader.failingProviders = [.pi]
        store.refreshLocalSpend(now: start.addingTimeInterval(120))
        await settle()
        XCTAssertEqual(loader.calls, 2)
        XCTAssertEqual(
            store.localSpendSnapshot?.pi?.todayCost, 1,
            "a failed provider scan must not drop its cached spend"
        )
        XCTAssertEqual(store.localSpendSnapshot?.openCode?.todayCost, 20)
        XCTAssertEqual(
            store.localSpendLoadedAt, start,
            "a partial failure must not stamp the cache fresh"
        )
        XCTAssertEqual(store.localSpendLoadedProviders, [.openCode])

        // The next open inside the TTL retries instead of serving the
        // merged copy as fresh.
        loader.failingProviders = []
        store.refreshLocalSpend(now: start.addingTimeInterval(130))
        await settle()
        XCTAssertEqual(loader.calls, 3)
        XCTAssertEqual(store.localSpendSnapshot?.pi?.todayCost, 3)
        XCTAssertEqual(store.localSpendSnapshot?.openCode?.todayCost, 30)
        XCTAssertEqual(store.localSpendLoadedAt, start.addingTimeInterval(130))
    }

    func testFirstLoadFailureIsNotCachedAsFreshEmpty() async {
        let loader = FakeLoader()
        loader.returnsEmpty = true
        let store = makeStore(loader: loader)
        let start = Date()

        store.refreshLocalSpend(now: start)
        await settle()
        XCTAssertEqual(loader.calls, 1)
        XCTAssertNil(
            store.localSpendSnapshot,
            "a failed first load must not cache an empty snapshot"
        )
        XCTAssertNil(store.localSpendLoadedAt)

        // The next open retries rather than waiting out a freshness TTL.
        loader.returnsEmpty = false
        store.refreshLocalSpend(now: start.addingTimeInterval(10))
        await settle()
        XCTAssertEqual(loader.calls, 2)
        XCTAssertEqual(store.localSpendSnapshot?.pi?.todayCost, 2)
        XCTAssertEqual(store.localSpendLoadedAt, start.addingTimeInterval(10))
    }

    func testFilteredSnapshotDropsRemovedProviders() {
        var snapshot = LocalSpendSnapshot()
        snapshot.pi = PiUsageClient.Totals()
        snapshot.openCode = OpenCodeUsageClient.Totals()

        let filtered = snapshot.filtered(to: [.pi])
        XCTAssertNotNil(filtered.pi)
        XCTAssertNil(filtered.openCode)
        XCTAssertFalse(filtered.isEmpty)
        XCTAssertTrue(LocalSpendSnapshot().isEmpty)
    }
}

@MainActor
final class QuotaChartMemoTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(
        accountID: String,
        provider: Provider = .claudeCode,
        ratio: Double?,
        hoursAgo: Double
    ) -> UsageHistoryEntry {
        UsageHistoryEntry(
            timestamp: now.addingTimeInterval(-hoursAgo * 3_600),
            accountID: accountID,
            accountName: "Old name",
            provider: provider,
            remainingRatio: ratio,
            primary: ""
        )
    }

    private var accounts: [QuotaChartAccount] {
        [QuotaChartAccount(id: "claude-1", name: "Claude", provider: .claudeCode, isError: false)]
    }

    func testBuilderRemapsSoleProviderHistoryAndAppliesRange() {
        let history = [
            entry(accountID: "claude-code", ratio: 0.8, hoursAgo: 2),
            entry(accountID: "claude-code", ratio: 0.6, hoursAgo: 1),
            entry(accountID: "claude-code", ratio: nil, hoursAgo: 0.5),
            entry(accountID: "claude-code", ratio: 0.9, hoursAgo: 72),
        ]
        let points = QuotaChartDataBuilder.points(
            history: history,
            accounts: accounts,
            rangeDays: 1,
            now: now
        )
        XCTAssertEqual(points.count, 2, "nil ratios and out-of-range entries are dropped")
        XCTAssertEqual(points.map(\.accountID), ["claude-1", "claude-1"])
        XCTAssertEqual(points.map(\.accountName), ["Claude", "Claude"])
        XCTAssertEqual(points.map(\.remainingRatio), [0.8, 0.6], "oldest first")
        XCTAssertEqual(QuotaChartDataBuilder.legendNames(from: points), ["Claude"])
    }

    func testStoreMemoServesUntilHistoryChanges() {
        let store = UsageStore(startsAutomatically: false)
        store.usageState.history = [entry(accountID: "claude-code", ratio: 0.8, hoursAgo: 2)]
        store.syncPublishedState()

        let first = store.quotaChartData(rangeDays: 1, accounts: accounts, now: now)
        XCTAssertEqual(first.points.count, 1)

        // Same inputs inside the TTL: the memoised result is served even
        // though the underlying history array was touched directly without
        // going through syncPublishedState (which owns the version bump).
        store.history = []
        let memoised = store.quotaChartData(rangeDays: 1, accounts: accounts, now: now.addingTimeInterval(10))
        XCTAssertEqual(memoised.points.count, 1)

        // A real history change through syncPublishedState invalidates.
        store.usageState.history = [
            entry(accountID: "claude-code", ratio: 0.8, hoursAgo: 2),
            entry(accountID: "claude-code", ratio: 0.5, hoursAgo: 1),
        ]
        store.syncPublishedState()
        let refreshed = store.quotaChartData(rangeDays: 1, accounts: accounts, now: now.addingTimeInterval(10))
        XCTAssertEqual(refreshed.points.count, 2)
    }

    func testStoreMemoExpiresWithTheMovingCutoff() {
        let store = UsageStore(startsAutomatically: false)
        store.usageState.history = [entry(accountID: "claude-code", ratio: 0.8, hoursAgo: 23.99)]
        store.syncPublishedState()

        let first = store.quotaChartData(rangeDays: 1, accounts: accounts, now: now)
        XCTAssertEqual(first.points.count, 1)

        // Past the memo TTL the 24h cutoff has moved beyond the entry.
        let later = store.quotaChartData(
            rangeDays: 1,
            accounts: accounts,
            now: now.addingTimeInterval(UsageStore.quotaChartCacheTTL + 120)
        )
        XCTAssertEqual(later.points.count, 0)
    }
}
