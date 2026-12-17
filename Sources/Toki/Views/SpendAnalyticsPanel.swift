import Charts
import SwiftUI

struct SpendAnalyticsPanel: View {
    @ObservedObject var store: UsageStore
    // Local spend totals live in the store's stale-while-revalidate cache, not
    // in view state: this view is recreated on every tab switch, so @State
    // totals meant a placeholder flash and a full rescan of the local stores
    // on every Analytics open. See UsageStore+Analytics.swift.
    // Persisted: the panel view is destroyed on every tab switch, so @State
    // reset the quota range to 24h each time Analytics was reopened.
    @AppStorage("toki.analyticsQuotaRange") private var selectedRange: TimeRange = .day
    @State private var selectedAgentID: Int32?

    enum TimeRange: String, CaseIterable, Identifiable {
        // Raw values are the persisted form, so keep them stable even if the
        // segmented-control labels change.
        case day = "day"
        case week = "week"
        case month = "month"
        case all = "all"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .day: return "24h"
            case .week: return "7d"
            case .month: return "30d"
            case .all: return "All"
            }
        }
        var caption: String {
            switch self {
            case .day: return "24 hours"
            case .week: return "7 days"
            case .month: return "30 days"
            case .all: return "recorded history"
            }
        }
        var days: Int? {
            switch self {
            case .day: return 1
            case .week: return 7
            case .month: return 30
            case .all: return nil
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if hiddenAccountCount > 0 {
                    Text(Self.hiddenAccountsFootnote(count: hiddenAccountCount))
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                // Answers first: what did I spend, how much quota is left.
                // The daily-usage heatmap is pattern detail and goes last.
                spendSection
                Divider()
                quotaSection
                Divider()
                UsageHeatmap(store: store)
            }
            .padding(2)
        }
        .frame(maxHeight: .infinity)
        .task { store.refreshLocalSpend() }
        // A local provider appearing while the tab is open has no cached
        // totals; revalidate for it instead of waiting for the next open.
        .onChange(of: store.localSpendProviders) { _, _ in
            store.refreshLocalSpend()
        }
    }

    /// Accounts the user has not hidden. Analytics is a display surface like
    /// the Accounts list and quota rings, so per-account rows and the quota
    /// chart respect hidden cards. Aggregate spend totals below stay
    /// complete: they are provider-level sums with no per-account split to
    /// subtract, and hiding a card is not a request to rewrite spend history.
    private var accountPartition: (visible: [AccountSnapshot], hidden: [AccountSnapshot]) {
        partitionHiddenAccounts(
            store.snapshots,
            hiddenAccountIDs: store.preferences.hiddenAccountIDs
        )
    }

    private var visibleSnapshots: [AccountSnapshot] {
        accountPartition.visible
    }

    /// Only hidden accounts that would otherwise render a row here count
    /// towards the footnote. Error and agent-detection-only snapshots never
    /// appear in Analytics, hidden or not, so naming them would mislead.
    private var hiddenAccountCount: Int {
        accountPartition.hidden.filter(Self.rendersInAnalytics).count
    }

    private var hiddenSpendAccountCount: Int {
        accountPartition.hidden.filter(Self.rendersSpendRowInAnalytics).count
    }

    private var hiddenQuotaAccountCount: Int {
        accountPartition.hidden.filter(Self.rendersQuotaRowInAnalytics).count
    }

    nonisolated static func rendersInAnalytics(_ snapshot: AccountSnapshot) -> Bool {
        rendersSpendRowInAnalytics(snapshot) || rendersQuotaRowInAnalytics(snapshot)
    }

    nonisolated static func rendersSpendRowInAnalytics(_ snapshot: AccountSnapshot) -> Bool {
        !snapshot.isError
            && !snapshot.isAgentDetectionOnly
            && snapshot.remainingRatio == nil
            && snapshot.menuBarValue != nil
    }

    nonisolated static func rendersQuotaRowInAnalytics(_ snapshot: AccountSnapshot) -> Bool {
        !snapshot.isError
            && !snapshot.isAgentDetectionOnly
            && (snapshot.remainingRatio?.isFinite ?? false)
    }

    private var spendSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Spend")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                // Stale-while-revalidate is invisible without this: totals can
                // be up to a minute old, and a background refresh otherwise
                // looks like numbers changing on their own.
                if let status = Self.spendStatusText(
                    isUpdating: store.isLoadingLocalSpend && store.localSpendSnapshot != nil,
                    loadedAt: store.localSpendLoadedAt
                ) {
                    if store.isLoadingLocalSpend && store.localSpendSnapshot != nil {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.6)
                            .frame(width: 12, height: 12)
                    }
                    Text(status)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            }

            let costProviders = visibleSnapshots.filter(Self.rendersSpendRowInAnalytics)
            if !costProviders.isEmpty {
                ForEach(costProviders) { snap in
                    HStack(spacing: 8) {
                        ProviderLogo(provider: snap.provider, size: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(snap.name)
                                .font(.system(size: 11, weight: .medium))
                            Text(snap.provider.displayName)
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        if let tokens = allTimeTokens(for: snap.provider) {
                            Text("\(formatCompact(tokens)) tokens")
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                        if let bar = snap.menuBarValue {
                            Text(bar)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentSurface()
                }
            }

            if isLoadingLocalTotals && hasLocalCostProvider {
                HStack(spacing: 4) {
                    spendBlock(label: "Today", money: .usd(0), tokens: 0)
                    spendBlock(label: "This week", money: .usd(0), tokens: 0)
                    spendBlock(label: "This month", money: .usd(0), tokens: 0)
                    spendBlock(label: "All time", money: .usd(0), tokens: 0)
                }
                .redacted(reason: .placeholder)
            } else {
                let rows = localSpendRows
                ForEach(rows, id: \.currencyCode) { row in
                    let tokens = row.allTimeTokens > 0
                    VStack(alignment: .leading, spacing: 4) {
                        if rows.count > 1 {
                            Text(row.currencyCode)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.tertiary)
                        }
                        HStack(spacing: 4) {
                            spendBlock(label: "Today", money: Money(amount: row.today, currencyCode: row.currencyCode), tokens: tokens ? row.todayTokens : nil)
                            spendBlock(label: "This week", money: Money(amount: row.week, currencyCode: row.currencyCode), tokens: tokens ? row.weekTokens : nil)
                            spendBlock(label: "This month", money: Money(amount: row.month, currencyCode: row.currencyCode), tokens: tokens ? row.monthTokens : nil)
                            spendBlock(label: "All time", money: Money(amount: row.allTime, currencyCode: row.currencyCode), tokens: tokens ? row.allTimeTokens : nil)
                        }
                    }
                }
            }

            let costAgents = store.activeAgents.filter { $0.sessionUsage?.cost != nil }
            if !costAgents.isEmpty {
                Text("Session Costs")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                let groups = sessionCostGroups(costAgents)
                ForEach(groups, id: \.currencyCode) { group in
                    sessionCostChart(
                        agents: group.agents,
                        currencyCode: group.currencyCode,
                        showsCurrencyLabel: groups.count > 1
                    )
                }
            }

            if !isLoadingLocalTotals && costProviders.isEmpty && piTotals == nil && openCodeTotals == nil && sarvamCodeTotals == nil && fxTotals == nil && costAgents.isEmpty {
                if hiddenSpendAccountCount > 0 {
                    emptyState(icon: "eye.slash", text: "Spend accounts are hidden. Unhide an account in Accounts to see its spend row here.")
                } else {
                    emptyState(icon: "dollarsign.circle", text: "No spend data yet. Spend from Pi, OpenCode, Sarvam Code and fx appears here.")
                }
            }
        }
    }

    private func spendBlock(label: String, money: Money, tokens: Double?) -> some View {
        VStack(spacing: 4) {
            Text(formatMoney(money))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let tokens {
                Text("\(formatCompact(tokens)) tokens")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(8)
        .contentSurface()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spendBlockAccessibilityLabel(label: label, money: money, tokens: tokens))
    }

    @ViewBuilder
    private func sessionCostChart(
        agents: [ActiveAgent],
        currencyCode: String,
        showsCurrencyLabel: Bool
    ) -> some View {
        let totalCost = agents.compactMap(\.sessionUsage?.cost).reduce(0, +)
        if showsCurrencyLabel {
            Text(currencyCode)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
        }
        Chart {
            ForEach(agents) { agent in
                if let cost = agent.sessionUsage?.cost {
                    SectorMark(
                        angle: .value("Cost", cost),
                        innerRadius: .ratio(0.62),
                        angularInset: 2
                    )
                    .foregroundStyle(by: .value("Agent", Self.sessionCostSeriesKey(title: agent.title, id: agent.id)))
                    .opacity(selectedAgentID == nil || selectedAgentID == agent.id ? 1 : 0.3)
                }
            }
        }
        .chartForegroundStyleScale(
            // Keyed by title plus process id, matching the marks: two agents
            // can share a title, and a title-only domain would collapse them
            // onto one colour while their rows keep separate dots.
            domain: agents.map { Self.sessionCostSeriesKey(title: $0.title, id: $0.id) },
            range: agents.indices.map { Self.quotaSeriesPalette[$0 % Self.quotaSeriesPalette.count] }
        )
        .chartLegend(.hidden)
        .frame(height: 110)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Session costs by agent. Total \(formatMoney(Money(amount: totalCost, currencyCode: currencyCode))).")
        .chartOverlay { _ in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            selectedAgentID = Self.agentID(at: location, in: geometry.size, agents: agents)
                        case .ended:
                            selectedAgentID = nil
                        }
                    }
            }
        }

        Group {
            if let selectedAgentID,
               let agent = agents.first(where: { $0.id == selectedAgentID }),
               let cost = agent.sessionUsage?.cost {
                HStack(spacing: 6) {
                    ProviderLogo(provider: agent.provider, size: 14)
                    Text(agent.title)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(formatMoney(Money(amount: cost, currencyCode: currencyCode)))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                }
            } else {
                HStack {
                    Text("Total")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Text(formatMoney(Money(amount: totalCost, currencyCode: currencyCode)))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                }
            }
        }
        .frame(height: 14)
        .padding(.horizontal, 4)

        VStack(spacing: 0) {
            ForEach(Array(agents.enumerated()), id: \.element.id) { index, agent in
                HStack(spacing: 8) {
                    Circle()
                        .fill(Self.quotaSeriesPalette[index % Self.quotaSeriesPalette.count])
                        .frame(width: 7, height: 7)
                    ProviderLogo(provider: agent.provider, size: 16)
                    Text(agent.title)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    if let usage = agent.sessionUsage, let cost = usage.cost {
                        // Share of the donut, so the chart's proportions are
                        // readable without hovering each slice.
                        if totalCost > 0 {
                            Text(Self.percentText(cost / totalCost))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Text(formatMoney(Money(amount: cost, currencyCode: usage.currencyCode)))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        Text("\(formatCompact(Double(usage.tokensInput + usage.tokensOutput))) tokens")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(8)
                .contentSurface()
                .onHover { isHovered in
                    selectedAgentID = isHovered ? agent.id : nil
                }
            }
        }
    }

    private func sessionCostGroups(_ agents: [ActiveAgent]) -> [(currencyCode: String, agents: [ActiveAgent])] {
        let billed = agents.filter { $0.sessionUsage?.cost != nil }
        let grouped: [String: [ActiveAgent]] = Dictionary(grouping: billed) { agent in
            agent.sessionUsage?.currencyCode ?? "USD"
        }
        return grouped
            .map { key, value -> (currencyCode: String, agents: [ActiveAgent]) in
                (currencyCode: key, agents: value.sorted { cost(of: $0) > cost(of: $1) })
            }
            .sorted { $0.currencyCode < $1.currencyCode }
    }

    private func cost(of agent: ActiveAgent) -> Double {
        agent.sessionUsage?.cost ?? 0
    }

    // MARK: - Quota (%)

    /// Which slice sits under a point, or nil when the pointer is outside the ring.
    ///
    /// Extracted and made static so the geometry can be tested without a rendered chart.
    /// Returns nil inside the donut hole and outside the outer edge, so the empty middle does
    /// not select whichever slice happens to be nearest.
    ///
    /// nonisolated: pure geometry over values, with no view state. Without it the method
    /// inherits the View's MainActor isolation and cannot be called from a synchronous test -
    /// which builds locally but fails under CI's stricter concurrency checking.
    nonisolated static func agentID(at point: CGPoint, in size: CGSize, agents: [ActiveAgent]) -> Int32? {
        let costs = agents.compactMap { agent -> (id: Int32, cost: Double)? in
            guard let cost = agent.sessionUsage?.cost, cost > 0 else { return nil }
            return (agent.id, cost)
        }
        let total = costs.reduce(0) { $0 + $1.cost }
        guard total > 0 else { return nil }

        // The chart is centred in its frame; the legend occupies the lower portion, so the
        // ring is centred on the square that the plot area actually occupies.
        let outerRadius = min(size.width, size.height) / 2
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let dx = point.x - center.x
        let dy = point.y - center.y
        let distance = (dx * dx + dy * dy).squareRoot()
        // innerRadius is .ratio(0.62) on the mark.
        guard distance >= outerRadius * 0.62, distance <= outerRadius else { return nil }

        // Clockwise from twelve o'clock. SwiftUI's y grows downward, hence -dy.
        var angle = atan2(dx, -dy)
        if angle < 0 { angle += 2 * .pi }
        let fraction = angle / (2 * .pi)

        var cumulative = 0.0
        for entry in costs {
            cumulative += entry.cost / total
            if fraction <= cumulative { return entry.id }
        }
        return costs.last?.id
    }

    private var quotaSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Quota")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Picker("Quota history range", selection: $selectedRange) {
                    ForEach(TimeRange.allCases) { range in
                        Text(range.label).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
            }

            // Quota-based account cards, tightest first: the account about to
            // run out is the one this section exists to surface.
            // Finite ratios only: a NaN would make the sort comparator
            // non-strict and the row order undefined.
            let quotaProviders = visibleSnapshots
                .filter(Self.rendersQuotaRowInAnalytics)
                .sorted { ($0.remainingRatio ?? 1) < ($1.remainingRatio ?? 1) }
            if !quotaProviders.isEmpty {
                ForEach(quotaProviders) { snap in
                    HStack(spacing: 8) {
                        ProviderLogo(provider: snap.provider, size: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(snap.name)
                                .font(.system(size: 11, weight: .medium))
                            Text(snap.provider.displayName)
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        if let ratio = snap.remainingRatio {
                            // "left" because a bare percent next to a quota
                            // account reads either way, and the chart below
                            // plots remaining, not used.
                            Text("\(Self.percentText(ratio)) left")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentSurface()
                }
            }

            // Quota history chart, memoised in the store: recomputing it here
            // re-filtered and re-sorted the full history on every render.
            let hiddenAccountIDs = Set(store.preferences.hiddenAccountIDs)
            let chart = store.quotaChartData(
                rangeDays: selectedRange.days,
                accounts: store.snapshots.map {
                    QuotaChartAccount(
                        id: $0.id,
                        name: $0.name,
                        provider: $0.provider,
                        isError: $0.isError,
                        isHidden: hiddenAccountIDs.contains($0.id)
                    )
                }
            )
            let points = chart.points
            if points.isEmpty {
                if quotaProviders.isEmpty && hiddenQuotaAccountCount > 0 {
                    emptyState(icon: "eye.slash", text: "Quota accounts are hidden. Unhide an account in Accounts to see its quota here.")
                } else if quotaProviders.isEmpty {
                    emptyState(icon: "chart.line.flattrend.xyaxis", text: "No quota data yet. Quota history builds up as accounts refresh.")
                } else {
                    emptyState(icon: "chart.line.flattrend.xyaxis", text: "Not enough history yet for this range. Try a shorter one, or check back after a few refreshes.")
                }
            } else {
                let series = chart.legendNames.enumerated().map { index, name in
                    QuotaLegendSeries(
                        name: name,
                        color: Self.quotaSeriesPalette[index % Self.quotaSeriesPalette.count]
                    )
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(selectedRange == .all ? "Quota remaining, all recorded history" : "Quota remaining over the last \(selectedRange.caption)")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    Chart {
                        ForEach(points) { point in
                            LineMark(
                                x: .value("Time", point.timestamp),
                                y: .value("Remaining", point.remainingRatio)
                            )
                            // Keyed on the display name, not the account id. The id is the registry's
                            // internal key ("claude-1-user@example.com"), and Charts puts the series
                            // value straight into the legend - so the legend was showing the raw key.
                            .foregroundStyle(by: .value("Account", point.accountName))
                            .lineStyle(StrokeStyle(lineWidth: 2))
                        }
                    }
                    .chartForegroundStyleScale(
                        domain: series.map(\.name),
                        range: series.map(\.color)
                    )
                    .chartYAxis {
                        AxisMarks(values: [0, 0.25, 0.5, 0.75, 1]) { _ in
                            AxisGridLine()
                            AxisValueLabel(format: PercentFormat())
                        }
                    }
                    .chartXAxis {
                        // Explicit marks and a range-appropriate format. The default produced labels
                        // like "Jul 20 at 10 PM" - long enough that they collided and truncated to
                        // "Jul 21 at 1…", which reads as a broken label rather than a time.
                        AxisMarks(values: .automatic(desiredCount: 4)) { value in
                            AxisGridLine()
                            if let date = value.as(Date.self) {
                                AxisValueLabel {
                                    Text(date, format: axisDateFormat)
                                        .font(.system(size: 9))
                                }
                            }
                        }
                    }
                    .chartYScale(domain: 0...1)
                    // SwiftUI Charts lays out bottom legends as an equal-width column grid, so one
                    // long account name stretches every column and leaves a wide gap after short
                    // names. Render a compact wrapping flow legend instead.
                    .chartLegend(.hidden)
                    .frame(height: 150)

                    WrappingLegendLayout(horizontalSpacing: 12, verticalSpacing: 6) {
                        ForEach(series) { item in
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(item.color)
                                    .frame(width: 7, height: 7)
                                Text(item.name)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Time labels scaled to the window being shown: a day of history wants clock times, a
    /// month wants dates. Showing both at every range is what made the labels too wide to fit.
    private var axisDateFormat: Date.FormatStyle {
        switch selectedRange {
        case .day:
            return .dateTime.hour()
        case .week:
            return .dateTime.weekday(.abbreviated).day()
        case .month, .all:
            return .dateTime.month(.abbreviated).day()
        }
    }

    private struct QuotaLegendSeries: Identifiable {
        let name: String
        let color: Color
        var id: String { name }
    }

    private static let quotaSeriesPalette: [Color] = [
        .blue, .green, .orange, .purple, .pink, .teal, .indigo, .mint
    ]

    // MARK: - Shared

    private func emptyState(icon: String, text: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 24))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
    }

    /// Cached totals filtered to the providers still present, so stale data
    /// renders immediately and a removed provider never lingers.
    private var localSpendSnapshot: LocalSpendSnapshot? {
        store.localSpendSnapshot?.filtered(to: store.localSpendProviders)
    }

    private var piTotals: PiUsageClient.Totals? { localSpendSnapshot?.pi }
    private var openCodeTotals: OpenCodeUsageClient.Totals? { localSpendSnapshot?.openCode }
    private var sarvamCodeTotals: SarvamCodeUsageClient.Totals? { localSpendSnapshot?.sarvam }
    private var fxTotals: FxUsageClient.Totals? { localSpendSnapshot?.fx }

    /// Placeholder only for the true first load. With anything cached, the
    /// stale totals stay on screen while revalidation runs behind them.
    private var isLoadingLocalTotals: Bool {
        store.isLoadingLocalSpend && store.localSpendSnapshot == nil
    }

    private var hasLocalCostProvider: Bool {
        store.snapshots.contains { $0.provider == .pi || $0.provider == .openCode || $0.provider == .sarvamCode || $0.provider == .fx }
    }

    private func allTimeTokens(for provider: Provider) -> Double? {
        switch provider {
        case .pi: return piTotals?.allTimeTokens
        case .openCode: return openCodeTotals?.allTimeTokens
        case .fx: return fxTotals?.allTimeTokens
        case .sarvamCode: return sarvamCodeTotals.map { Double($0.allTimeTokens) }
        default: return nil
        }
    }

    typealias LocalSpendRow = Toki.LocalSpendRow

    private var localSpendRows: [LocalSpendRow] {
        localSpendSnapshot?.rows ?? []
    }

    // MARK: - Pure formatting (tested)

    /// Whole percent, rounded and clamped, with the ends kept honest: a
    /// nearly exhausted 0.4% reads "<1%", not "0%", and 99.9% remaining
    /// reads ">99%", not "100%". Only an exact 0 or 1 earns those labels.
    /// Non-finite input reads "0%" rather than trapping on conversion.
    nonisolated static func percentText(_ ratio: Double) -> String {
        guard ratio.isFinite else { return "0%" }
        let clamped = min(max(ratio, 0), 1)
        let rounded = Int((clamped * 100).rounded())
        if clamped > 0 && rounded == 0 { return "<1%" }
        if clamped < 1 && rounded == 100 { return ">99%" }
        return "\(rounded)%"
    }

    /// Footnote for hidden accounts. Scoped to rows and the quota chart:
    /// aggregate spend totals, session costs and the heatmap are
    /// provider-level and still include hidden accounts' providers, so
    /// claiming the accounts are absent from Analytics would overstate it.
    nonisolated static func hiddenAccountsFootnote(count: Int) -> String {
        count == 1
            ? "1 hidden account's rows are not shown; totals still include every provider"
            : "\(count) hidden accounts' rows are not shown; totals still include every provider"
    }

    /// Unique donut series key per agent. Titles repeat across agents, so
    /// the process id is part of the key; rows still display the title.
    nonisolated static func sessionCostSeriesKey(title: String, id: Int32) -> String {
        "\(title)#\(id)"
    }

    // Shared formatter, reconfigured per call under a lock: allocating one
    // on every body evaluation was needless work for a header label.
    // nonisolated(unsafe) because DateFormatter is not Sendable and this
    // helper is called off the main actor in tests.
    nonisolated(unsafe) private static let spendStatusFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
    nonisolated(unsafe) private static let spendStatusFormatterLock = NSLock()

    /// Freshness line for the spend header. Nil before the first load lands
    /// (the placeholder blocks already say loading) so the header never
    /// claims an update time that does not exist.
    nonisolated static func spendStatusText(
        isUpdating: Bool,
        loadedAt: Date?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        if isUpdating { return "Updating\u{2026}" }
        guard let loadedAt else { return nil }
        spendStatusFormatterLock.lock()
        defer { spendStatusFormatterLock.unlock() }
        let formatter = spendStatusFormatter
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = calendar.isDate(loadedAt, inSameDayAs: now) ? "HH:mm" : "MMM d HH:mm"
        return "Updated \(formatter.string(from: loadedAt))"
    }

    nonisolated static func spendBlockAccessibilityLabel(label: String, money: Money, tokens: Double?) -> String {
        var text = "\(label): \(formatMoney(money))"
        if let tokens {
            text += ", \(formatCompact(tokens)) tokens"
        }
        return text
    }

    nonisolated static func spendRows(
        pi: PiUsageClient.Totals?,
        openCode: OpenCodeUsageClient.Totals?,
        fx: FxUsageClient.Totals?,
        sarvam: SarvamCodeUsageClient.Totals?
    ) -> [LocalSpendRow] {
        SpendReportService.spendRows(pi: pi, openCode: openCode, fx: fx, sarvam: sarvam)
    }
}

private struct PercentFormat: FormatStyle {
    typealias FormatInput = Double
    typealias FormatOutput = String

    func format(_ value: Double) -> String {
        SpendAnalyticsPanel.percentText(value)
    }
}

private struct WrappingLegendLayout: Layout {
    var horizontalSpacing: CGFloat = 12
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > 0, x + horizontalSpacing + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if x > 0 { x += horizontalSpacing }
            x += size.width
            usedWidth = max(usedWidth, x)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > bounds.minX, x + horizontalSpacing + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if x > bounds.minX { x += horizontalSpacing }
            subview.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: min(size.width, maxWidth), height: size.height)
            )
            x += size.width
            rowHeight = max(rowHeight, size.height)
        }
    }
}
