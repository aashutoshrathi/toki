import Foundation

struct LocalSpendRow: Equatable, Sendable {
    let currencyCode: String
    var today = 0.0
    var week = 0.0
    var month = 0.0
    var allTime = 0.0
    var todayTokens = 0.0
    var weekTokens = 0.0
    var monthTokens = 0.0
    var allTimeTokens = 0.0
}

struct ProviderSpendBreakdown: Equatable, Sendable {
    let provider: Provider
    let provenance: String
    let todayByCurrency: [String: Double]
    let weekByCurrency: [String: Double]
    let monthByCurrency: [String: Double]
    let allTimeByCurrency: [String: Double]
    let todayTokens: Double
    let weekTokens: Double
    let monthTokens: Double
    let allTimeTokens: Double
}

struct LocalSpendSnapshot: Equatable, Sendable {
    var pi: PiUsageClient.Totals?
    var openCode: OpenCodeUsageClient.Totals?
    var sarvam: SarvamCodeUsageClient.Totals?
    var fx: FxUsageClient.Totals?

    /// True when no provider produced totals at all - every local store was
    /// absent or unreadable. Distinct from totals that are present but zero.
    var isEmpty: Bool {
        pi == nil && openCode == nil && sarvam == nil && fx == nil
    }

    /// The same snapshot with totals for providers outside `providers`
    /// dropped, so a cached snapshot never shows spend for a provider that
    /// has since been removed or stopped being detected.
    func filtered(to providers: Set<Provider>) -> LocalSpendSnapshot {
        var copy = self
        if !providers.contains(.pi) { copy.pi = nil }
        if !providers.contains(.openCode) { copy.openCode = nil }
        if !providers.contains(.sarvamCode) { copy.sarvam = nil }
        if !providers.contains(.fx) { copy.fx = nil }
        return copy
    }

    /// Requested providers that produced no totals. The loader only asks a
    /// provider to aggregate when it was requested, and each aggregate
    /// throws (absent or unreadable store) into a nil, so a requested nil
    /// is a failed scan, not a provider with nothing to report.
    func failedProviders(requested: Set<Provider>) -> Set<Provider> {
        var failed: Set<Provider> = []
        if requested.contains(.pi), pi == nil { failed.insert(.pi) }
        if requested.contains(.openCode), openCode == nil { failed.insert(.openCode) }
        if requested.contains(.sarvamCode), sarvam == nil { failed.insert(.sarvamCode) }
        if requested.contains(.fx), fx == nil { failed.insert(.fx) }
        return failed
    }

    /// Fresh totals merged over this cached snapshot, per provider: a
    /// requested provider whose scan failed keeps its cached totals instead
    /// of vanishing from the aggregate, and providers that were not
    /// requested are dropped, as a wholesale replacement would drop them.
    func mergingFresh(_ fresh: LocalSpendSnapshot, requested: Set<Provider>) -> LocalSpendSnapshot {
        var merged = LocalSpendSnapshot()
        if requested.contains(.pi) { merged.pi = fresh.pi ?? pi }
        if requested.contains(.openCode) { merged.openCode = fresh.openCode ?? openCode }
        if requested.contains(.sarvamCode) { merged.sarvam = fresh.sarvam ?? sarvam }
        if requested.contains(.fx) { merged.fx = fresh.fx ?? fx }
        return merged
    }

    var rows: [LocalSpendRow] {
        SpendReportService.spendRows(pi: pi, openCode: openCode, fx: fx, sarvam: sarvam)
    }

    var providerBreakdowns: [ProviderSpendBreakdown] {
        var result: [ProviderSpendBreakdown] = []
        if let pi {
            result.append(ProviderSpendBreakdown(
                provider: .pi,
                provenance: "local_estimate",
                todayByCurrency: ["USD": pi.todayCost],
                weekByCurrency: ["USD": pi.weekCost],
                monthByCurrency: ["USD": pi.monthCost],
                allTimeByCurrency: ["USD": pi.allTimeCost],
                todayTokens: pi.todayTokens,
                weekTokens: pi.weekTokens,
                monthTokens: pi.monthTokens,
                allTimeTokens: pi.allTimeTokens
            ))
        }
        if let openCode {
            result.append(ProviderSpendBreakdown(
                provider: .openCode,
                provenance: "local_estimate",
                todayByCurrency: ["USD": openCode.todayCost],
                weekByCurrency: ["USD": openCode.weekCost],
                monthByCurrency: ["USD": openCode.monthCost],
                allTimeByCurrency: ["USD": openCode.allTimeCost],
                todayTokens: openCode.todayTokens,
                weekTokens: openCode.weekTokens,
                monthTokens: openCode.monthTokens,
                allTimeTokens: openCode.allTimeTokens
            ))
        }
        if let fx {
            result.append(ProviderSpendBreakdown(
                provider: .fx,
                provenance: "provider_reported",
                todayByCurrency: ["USD": fx.todayCost],
                weekByCurrency: ["USD": fx.weekCost],
                monthByCurrency: ["USD": fx.monthCost],
                allTimeByCurrency: ["USD": fx.allTimeCost],
                todayTokens: fx.todayTokens,
                weekTokens: fx.weekTokens,
                monthTokens: fx.monthTokens,
                allTimeTokens: fx.allTimeTokens
            ))
        }
        if let sarvam {
            func dict(_ totals: MoneyTotals) -> [String: Double] {
                Dictionary(uniqueKeysWithValues: totals.sortedMoney.map { ($0.currencyCode, $0.amount) })
            }
            result.append(ProviderSpendBreakdown(
                provider: .sarvamCode,
                provenance: "local_estimate",
                todayByCurrency: dict(sarvam.todayCosts),
                weekByCurrency: dict(sarvam.weekCosts),
                monthByCurrency: dict(sarvam.monthCosts),
                allTimeByCurrency: dict(sarvam.allTimeCosts),
                todayTokens: Double(sarvam.todayTokens),
                weekTokens: Double(sarvam.weekTokens),
                monthTokens: Double(sarvam.monthTokens),
                allTimeTokens: Double(sarvam.allTimeTokens)
            ))
        }
        return result
    }
}

enum SpendReportService {
    static func loadLocalTotals(providers: Set<Provider>? = nil) async -> LocalSpendSnapshot {
        func shouldLoad(_ provider: Provider) -> Bool {
            guard let providers else { return true }
            return providers.contains(provider)
        }
        // Each aggregate scans a different tool's on-disk store (JSONL trees,
        // a SQLite database through the sqlite3 CLI, a ledger file) and none
        // of them depends on another, so run them concurrently instead of
        // paying the sum of all four scans on every revalidation.
        async let pi = load(enabled: shouldLoad(.pi)) { try? PiUsageClient.aggregate() }
        async let openCode = load(enabled: shouldLoad(.openCode)) { try? OpenCodeUsageClient.aggregate() }
        async let sarvam = load(enabled: shouldLoad(.sarvamCode)) { try? SarvamCodeUsageClient.aggregate() }
        async let fx = load(enabled: shouldLoad(.fx)) { try? FxUsageClient.aggregate() }
        var snapshot = LocalSpendSnapshot()
        snapshot.pi = await pi
        snapshot.openCode = await openCode
        snapshot.sarvam = await sarvam
        snapshot.fx = await fx
        return snapshot
    }

    private static func load<T: Sendable>(
        enabled: Bool,
        _ work: @escaping @Sendable () -> T?
    ) async -> T? {
        guard enabled else { return nil }
        return await Task.detached(priority: .utility) { work() }.value
    }

    static func spendRows(
        pi: PiUsageClient.Totals?,
        openCode: OpenCodeUsageClient.Totals?,
        fx: FxUsageClient.Totals?,
        sarvam: SarvamCodeUsageClient.Totals?
    ) -> [LocalSpendRow] {
        var rows: [String: LocalSpendRow] = [:]
        func add(_ amount: Double, currency: String, keyPath: WritableKeyPath<LocalSpendRow, Double>) {
            var row = rows[currency] ?? LocalSpendRow(currencyCode: currency)
            row[keyPath: keyPath] += amount
            rows[currency] = row
        }
        func addUSD(costs: (Double, Double, Double, Double), tokens: (Double, Double, Double, Double)) {
            add(costs.0, currency: "USD", keyPath: \.today)
            add(costs.1, currency: "USD", keyPath: \.week)
            add(costs.2, currency: "USD", keyPath: \.month)
            add(costs.3, currency: "USD", keyPath: \.allTime)
            add(tokens.0, currency: "USD", keyPath: \.todayTokens)
            add(tokens.1, currency: "USD", keyPath: \.weekTokens)
            add(tokens.2, currency: "USD", keyPath: \.monthTokens)
            add(tokens.3, currency: "USD", keyPath: \.allTimeTokens)
        }

        if let pi {
            addUSD(
                costs: (pi.todayCost, pi.weekCost, pi.monthCost, pi.allTimeCost),
                tokens: (pi.todayTokens, pi.weekTokens, pi.monthTokens, pi.allTimeTokens)
            )
        }
        if let openCode {
            addUSD(
                costs: (openCode.todayCost, openCode.weekCost, openCode.monthCost, openCode.allTimeCost),
                tokens: (openCode.todayTokens, openCode.weekTokens, openCode.monthTokens, openCode.allTimeTokens)
            )
        }
        if let fx {
            addUSD(
                costs: (fx.todayCost, fx.weekCost, fx.monthCost, fx.allTimeCost),
                tokens: (fx.todayTokens, fx.weekTokens, fx.monthTokens, fx.allTimeTokens)
            )
        }
        if let sarvam {
            for money in sarvam.todayCosts.sortedMoney { add(money.amount, currency: money.currencyCode, keyPath: \.today) }
            for money in sarvam.weekCosts.sortedMoney { add(money.amount, currency: money.currencyCode, keyPath: \.week) }
            for money in sarvam.monthCosts.sortedMoney { add(money.amount, currency: money.currencyCode, keyPath: \.month) }
            for money in sarvam.allTimeCosts.sortedMoney { add(money.amount, currency: money.currencyCode, keyPath: \.allTime) }
            let base = dominantCurrency(sarvam.allTimeCosts) ?? "USD"
            add(Double(sarvam.todayTokens), currency: dominantCurrency(sarvam.todayCosts) ?? base, keyPath: \.todayTokens)
            add(Double(sarvam.weekTokens), currency: dominantCurrency(sarvam.weekCosts) ?? base, keyPath: \.weekTokens)
            add(Double(sarvam.monthTokens), currency: dominantCurrency(sarvam.monthCosts) ?? base, keyPath: \.monthTokens)
            add(Double(sarvam.allTimeTokens), currency: base, keyPath: \.allTimeTokens)
        }
        return rows.values.sorted { $0.currencyCode < $1.currencyCode }
    }

    private static func dominantCurrency(_ totals: MoneyTotals) -> String? {
        totals.sortedMoney.max { $0.amount < $1.amount }?.currencyCode
    }
}
