import Foundation

/// What opening the Analytics tab should do about the local spend totals.
///
/// The totals come from scanning other tools' on-disk stores (Pi/Sarvam JSONL,
/// OpenCode's SQLite database via the sqlite3 CLI, fx's ledger), which is far
/// too slow to redo on every tab switch - and the panel view is destroyed and
/// recreated on each switch, so view state cannot cache them. The store can.
enum LocalSpendRevalidation: Equatable {
    /// Nothing cached yet: load, and the panel may show its placeholder.
    case loadInitial
    /// Stale data exists: keep showing it, refresh behind it.
    case revalidate
    /// Cached data is fresh enough: do nothing.
    case serveFresh
    /// A load is already in flight: join it by doing nothing.
    case coalesce
}

enum LocalSpendCachePolicy {
    /// How long loaded totals are served without rescanning the local stores.
    /// Short enough that spend from a working agent shows up on a later tab
    /// open, long enough that flipping between tabs never rescans.
    static let freshnessTTL: TimeInterval = 60

    /// Providers whose totals are read from local stores.
    static let localProviders: Set<Provider> = [.pi, .openCode, .sarvamCode, .fx]

    static func decision(
        hasCached: Bool,
        loadedAt: Date?,
        loadedProviders: Set<Provider>,
        requestedProviders: Set<Provider>,
        isLoading: Bool,
        now: Date,
        ttl: TimeInterval = freshnessTTL
    ) -> LocalSpendRevalidation {
        if isLoading { return .coalesce }
        guard hasCached else { return .loadInitial }
        // A local provider that was not in the last load (newly detected or
        // configured) has no stale data to serve, so freshness does not apply.
        // A provider that disappeared needs no reload: the panel filters the
        // cached snapshot to the providers still present.
        guard requestedProviders.isSubset(of: loadedProviders) else { return .revalidate }
        guard let loadedAt, now.timeIntervalSince(loadedAt) < ttl else { return .revalidate }
        return .serveFresh
    }
}

extension UsageStore {
    /// Local providers currently present in the snapshots.
    var localSpendProviders: Set<Provider> {
        Set(snapshots.map(\.provider)).intersection(LocalSpendCachePolicy.localProviders)
    }

    /// Stale-while-revalidate entry point for the Analytics tab. Safe to call
    /// on every tab open and whenever the provider set changes: fresh cache
    /// and in-flight loads both make it a no-op.
    func refreshLocalSpend(now: Date = Date()) {
        let requested = localSpendProviders
        let decision = LocalSpendCachePolicy.decision(
            hasCached: localSpendSnapshot != nil,
            loadedAt: localSpendLoadedAt,
            loadedProviders: localSpendLoadedProviders,
            requestedProviders: requested,
            isLoading: isLoadingLocalSpend,
            now: now
        )
        guard decision == .loadInitial || decision == .revalidate else { return }

        isLoadingLocalSpend = true
        let loader = localSpendLoader
        Task {
            let fresh = await loader(requested)
            isLoadingLocalSpend = false
            let failed = fresh.failedProviders(requested: requested)
            // A scan that read nothing at all (every store unreadable) must
            // not clobber good stale data with an empty tab, and must not
            // stamp the cache fresh either - the next tab open retries.
            // With nothing cached, storing the empty result would stamp a
            // first-load failure as fresh and suppress that retry, so leave
            // the snapshot nil and let the next open load again. Mirrors
            // refreshDailyActivity's complete-failure handling.
            if fresh.isEmpty, !requested.isEmpty {
                if !localSpendProviders.isSubset(of: requested) {
                    refreshLocalSpend()
                }
                return
            }
            // Partial failure: keep each failed provider's cached totals
            // rather than dropping its spend from the aggregate, and do not
            // stamp the cache fresh, so the next tab open retries the
            // failed stores instead of serving the merged copy for a TTL.
            let merged = (localSpendSnapshot ?? LocalSpendSnapshot())
                .mergingFresh(fresh, requested: requested)
            if merged != localSpendSnapshot {
                localSpendSnapshot = merged
            }
            if failed.isEmpty {
                // Stamped with the load's start, so a slow scan does not
                // extend its own freshness window.
                localSpendLoadedAt = now
            }
            // Failed providers are not recorded as loaded, so the next tab
            // open revalidates for them even inside the freshness TTL (the
            // new-provider case, where the previous stamp is still fresh).
            localSpendLoadedProviders = requested.subtracting(failed)
            // A provider that appeared while the scan was running was not in
            // it; revalidate once more rather than waiting out the TTL.
            if !localSpendProviders.isSubset(of: requested) {
                refreshLocalSpend()
            }
        }
    }

    // MARK: - Quota chart memo

    // Internal, not private: the cache dictionary itself is declared on
    // UsageStore in UsageStore.swift, and Swift privacy is file-scoped.
    struct QuotaChartCacheKey: Hashable {
        let rangeDays: Int?
        let accounts: [QuotaChartAccount]
        let historyVersion: Int
    }

    struct CachedQuotaChart {
        let points: [QuotaChartPoint]
        let legendNames: [String]
        let computedAt: Date
    }

    /// How long a computed chart is served before the moving time cutoff is
    /// re-applied. History or account changes invalidate immediately via the
    /// key; this only bounds how stale the range boundary can get.
    static var quotaChartCacheTTL: TimeInterval { 30 }

    /// Memoised quota-history points + legend for the Analytics chart.
    /// The panel body re-evaluates on every store publish and every hover;
    /// without this, each one re-filtered and re-sorted the full history.
    func quotaChartData(
        rangeDays: Int?,
        accounts: [QuotaChartAccount],
        now: Date = Date()
    ) -> (points: [QuotaChartPoint], legendNames: [String]) {
        let key = QuotaChartCacheKey(rangeDays: rangeDays, accounts: accounts, historyVersion: historyVersion)
        if let cached = quotaChartCache[key],
           now.timeIntervalSince(cached.computedAt) < Self.quotaChartCacheTTL {
            return (cached.points, cached.legendNames)
        }
        let points = QuotaChartDataBuilder.points(
            history: history,
            accounts: accounts,
            rangeDays: rangeDays,
            now: now
        )
        let legendNames = QuotaChartDataBuilder.legendNames(from: points)
        // Ranges are few and account sets change rarely; a small cap keeps
        // stale keys from accumulating over a long-running menu-bar session.
        if quotaChartCache.count >= 8 {
            quotaChartCache.removeAll()
        }
        quotaChartCache[key] = CachedQuotaChart(points: points, legendNames: legendNames, computedAt: now)
        return (points, legendNames)
    }
}
