import Foundation

/// One point on the Analytics quota-history chart.
struct QuotaChartPoint: Identifiable, Equatable, Sendable {
    let id: String
    let timestamp: Date
    let accountID: String
    let accountName: String
    let remainingRatio: Double

    init(timestamp: Date, accountID: String, accountName: String, remainingRatio: Double) {
        self.id = "\(timestamp.timeIntervalSince1970)-\(accountID)"
        self.timestamp = timestamp
        self.accountID = accountID
        self.accountName = accountName
        self.remainingRatio = remainingRatio
    }
}

/// The slice of an account snapshot the quota chart depends on. Kept small and
/// Hashable so it can be part of the chart cache key: a rename or an account
/// appearing/disappearing invalidates, an unrelated quota tick does not.
struct QuotaChartAccount: Hashable, Sendable {
    let id: String
    let name: String
    let provider: Provider
    let isError: Bool
    /// Hidden accounts are passed explicitly so their history can be
    /// excluded, rather than remapped onto a visible sibling.
    var isHidden: Bool = false
}

/// Pure quota-history aggregation, extracted from the view so the store can
/// memoise it instead of the panel re-filtering and re-sorting the whole
/// history on every body evaluation (hover alone re-renders the panel).
enum QuotaChartDataBuilder {
    static func points(
        history: [UsageHistoryEntry],
        accounts: [QuotaChartAccount],
        rangeDays: Int?,
        now: Date
    ) -> [QuotaChartPoint] {
        let cutoff = rangeDays.flatMap { Calendar.current.date(byAdding: .day, value: -$0, to: now) }
        let visibleAccounts = accounts.filter { !$0.isHidden }
        let hiddenAccountIDs = Set(accounts.filter(\.isHidden).map(\.id))
        let aliasMap = Dictionary(visibleAccounts.map { ($0.id, $0.name) }, uniquingKeysWith: { _, last in last })
        // When a provider has exactly one active visible account, remap its
        // legacy history entries to that account's ID. This prevents old
        // auto-detected IDs (e.g. "claude-code") and configured IDs (e.g.
        // "claude-1-user@gmail.com") from appearing as separate lines.
        // Entries belonging to a hidden account are never remapped: they
        // would otherwise be attributed to the visible sibling.
        let activeByProvider = Dictionary(
            grouping: visibleAccounts.filter { !$0.isError },
            by: \.provider
        )
        let remapTable: [String: String] = history.reduce(into: [:]) { table, entry in
            guard table[entry.accountID] == nil,
                  !hiddenAccountIDs.contains(entry.accountID),
                  let active = activeByProvider[entry.provider],
                  active.count == 1, let sole = active.first,
                  sole.id != entry.accountID else { return }
            table[entry.accountID] = sole.id
        }
        return history
            .filter { entry in
                guard let cutoff else { return true }
                return entry.timestamp >= cutoff
            }
            .compactMap { entry -> QuotaChartPoint? in
                guard let ratio = entry.remainingRatio, ratio.isFinite else { return nil }
                let resolvedID = remapTable[entry.accountID] ?? entry.accountID
                // Only accounts the panel passed as visible render, apart
                // from legacy IDs remapped onto a sole visible account.
                guard let accountName = aliasMap[resolvedID] else { return nil }
                return QuotaChartPoint(
                    timestamp: entry.timestamp,
                    accountID: resolvedID,
                    accountName: accountName,
                    remainingRatio: ratio
                )
            }
            .sorted { $0.timestamp < $1.timestamp }
    }

    /// Series names in first-appearance order, for the legend and colour scale.
    static func legendNames(from points: [QuotaChartPoint]) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for point in points where seen.insert(point.accountName).inserted {
            names.append(point.accountName)
        }
        return names
    }
}
