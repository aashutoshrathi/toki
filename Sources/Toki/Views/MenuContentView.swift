import SwiftUI

struct MenuContentView: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var updateChecker: UpdateChecker
    /// Opens the standalone setup window. The app delegate owns the window, so the menu only
    /// has to ask for it.
    var onShowOnboarding: () -> Void = {}
    @ObservedObject private var remoteServer = RemoteControlServer.shared
    @State private var selectedTab: TokiTab = .accounts
    @State private var showConfig = false
    @State private var focusRemoteControlSettings = false
    @State private var showChangelog = false
    @State private var showMoreActions = false
    @State private var hoveredMoreAction: String?

    private enum TokiTab: String, CaseIterable, Identifiable {
        case accounts = "Accounts"
        case agents = "Agents"
        case analytics = "Analytics"
        case events = "Events"

        var id: String { rawValue }

        var systemImage: String {
            switch self {
            case .accounts: return "person.crop.circle"
            case .events: return "bell.badge"
            case .agents: return "terminal"
            case .analytics: return "chart.bar.xaxis"
            }
        }
    }

    var body: some View {
        Group {
            if showConfig {
                ConfigPage(
                    store: store,
                    updateChecker: updateChecker,
                    focusRemoteControl: focusRemoteControlSettings
                ) {
                    showConfig = false
                }
            } else if showChangelog {
                ChangelogPage { showChangelog = false }
            } else {
                mainContent
            }
        }
        // Keep the popover frame stable while switching tabs. Allowing the hosting controller to
        // follow each tab's preferred height makes AppKit re-anchor the panel while the menu bar
        // auto-hides, which can move the entire popover to the left edge of the screen.
        .frame(width: popoverWidth(), height: popoverHeight(), alignment: .top)
    }

    @ViewBuilder
    private var mainContent: some View {
        if #available(macOS 26, *) {
            contentBody
                .safeAreaBar(edge: .top, spacing: 0) {
                    functionalBar
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                        .padding(.bottom, 6)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            VStack(spacing: 0) {
                functionalBar
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
                contentBody
            }
        }
    }

    private var contentBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            UpdateStatusBanners(updateChecker: updateChecker)
            if let session = store.session {
                SessionRecordingCard(startedAt: session.startedAt)
            }
            if store.needsOnboarding {
                // Nothing else is on screen during onboarding, so this is the one place the body
                // itself can scroll without nesting inside a tab's own scroll view.
                ScrollView(.vertical) {
                    OnboardingView(store: store) { showConfig = true }
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                // Connecting an account ends onboarding but not setup: the permissions Toki needs
                // to actually be useful are still unanswered, so the first-run checklist stays
                // until it is worked through or put away. Only for an install that started from
                // nothing - an existing one finds the same list in Settings.
                if store.preferences.setupChecklistStarted, !store.preferences.setupChecklistCompleted {
                    SetupChecklistView(store: store, mode: .firstRun, showsDismiss: true)
                        .padding(10)
                        .contentSurface()
                }
                if store.preferences.aiInsightEnabled {
                    overview
                }
                tabBar
                if let configError = store.configError {
                    ErrorBanner(message: configError)
                }
                tabContent
            }

            if store.debugMode {
                debugPanel
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 12)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var functionalBar: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 0) {
                functionalBarContents
            }
        } else {
            functionalBarContents
        }
    }

    private var functionalBarContents: some View {
        HStack(alignment: .center, spacing: 7) {
            TokiLogoMark(size: 28)
                .accessibilityHidden(true)

            Text("/toki")
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .fixedSize()

            Text("v\(appVersion)")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .functionalGlass(in: Capsule(), interactive: true)
                .accessibilityLabel("Toki version \(appVersion)")
                .onTapGesture(count: 7) {
                    store.toggleDebug()
                }

            if let prerelease = prereleaseBadge(for: UpdateChecker.installedVersion) {
                Text(prerelease)
                    .font(.system(size: 8, weight: .heavy))
                    .tracking(0.4)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 0.45, green: 0.35, blue: 0.95),
                                     Color(red: 0.85, green: 0.35, blue: 0.65)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: Capsule()
                    )
                    .fixedSize()
                    .help("You are on a prerelease build")
                    .accessibilityLabel("Prerelease build, \(prerelease)")
            }

            Spacer(minLength: 0)
            headerControls
        }
        .frame(height: 28)
    }

    private var headerControls: some View {
        HStack(spacing: 8) {
            if remoteServer.isRunning {
                Button {
                    focusRemoteControlSettings = true
                    showConfig = true
                } label: {
                    Image(systemName: "arcade.stick")
                        .frame(width: 13, height: 13)
                        .contentShape(Rectangle())
                }
                .functionalControlStyle()
                .foregroundStyle(Color.teal)
                .help("Remote Control is on — open its Settings")
                .accessibilityLabel("Remote Control is on. Open Remote Control Settings")
                .pointerOnHover()
            }

            HStack(spacing: 5) {
                Button {
                    store.refresh(minimumRefreshInterval: 60)
                } label: {
                    Group {
                        if store.isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.7)
                        } else if !store.isNetworkAvailable {
                            Image(systemName: "wifi.slash")
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .frame(width: 13, height: 13)
                    .contentShape(Rectangle())
                }
                .functionalControlStyle()
                .disabled(store.isRefreshing || !store.isNetworkAvailable)
                .help(
                    store.isRefreshing
                        ? "Refreshing…"
                        : (store.isNetworkAvailable
                            ? "Refresh"
                            : "Offline — usage refreshes automatically when the connection returns")
                )
                .pointerOnHover()

                Button {
                    store.hidesSensitiveInfo.toggle()
                } label: {
                    Image(systemName: store.hidesSensitiveInfo ? "eye.slash" : "eye")
                        .frame(width: 13, height: 13)
                        .contentShape(Rectangle())
                }
                .functionalControlStyle()
                .foregroundStyle(store.hidesSensitiveInfo ? Color.blue : Color.primary)
                .help(store.hidesSensitiveInfo ? "Showing masked emails and org info - click to reveal" : "Hide emails and org info for screenshots")
                .accessibilityLabel(store.hidesSensitiveInfo ? "Reveal sensitive info" : "Hide sensitive info")
                .pointerOnHover()
            }

            HStack(spacing: 5) {
                Button {
                    focusRemoteControlSettings = false
                    showConfig = true
                } label: {
                    Image(systemName: "gearshape")
                        .frame(width: 13, height: 13)
                        .contentShape(Rectangle())
                }
                .functionalControlStyle()
                .help("Settings")
                .pointerOnHover()

                // A popover rather than a Menu: SwiftUI hands a Menu's rows to AppKit as
                // NSMenuItems, which keep the arrow cursor and the system highlight, so the
                // rows here could not pick up the pointer and hover treatment every other
                // control in this panel has.
                Button {
                    showMoreActions.toggle()
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 13, height: 13)
                        .contentShape(Rectangle())
                }
                .functionalControlStyle()
                .help("More")
                .accessibilityLabel("More actions")
                .pointerOnHover()
                .popover(isPresented: $showMoreActions, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        moreActionRow(title: "Set up Toki…", icon: "sparkles") {
                            onShowOnboarding()
                        }
                        moreActionRow(title: "What's New", icon: "doc.text") {
                            showChangelog = true
                        }
                        Divider()
                            .padding(.horizontal, 6)
                        moreActionRow(title: "Quit Toki", icon: "power", isDestructive: true) {
                            NSApp.terminate(nil)
                        }
                    }
                    .padding(6)
                    .frame(width: 170)
                }
            }
        }
        .font(.system(size: 13, weight: .semibold))
    }

    private var overview: some View {
        AIInsightCard(
            summary: store.aiInsight?.summary ?? "\(store.recommendation.title) - \(store.recommendation.detail)",
            suggestions: store.aiInsight?.suggestions ?? [],
            isAI: store.aiInsight != nil,
            isUpdating: store.isGeneratingInsight,
            switchAction: smartSwitchAction
        )
    }

    private var smartSwitchAction: StatBlockAction? {
        guard store.recommendation.switchTarget != nil else { return nil }
        return StatBlockAction(
            systemImage: "arrow.triangle.2.circlepath",
            help: "Switch Claude Code to \(recommendedAgentText)"
        ) {
            store.switchBestAccount()
        }
    }

    private var recommendedAgentText: String {
        if let accountID = store.recommendation.accountID,
           let snapshot = store.snapshots.first(where: { $0.id == accountID }) {
            return snapshot.name
        }

        if store.recommendation.title == "Connect an account" {
            return "Connect"
        }

        return store.recommendation.title
            .replacingOccurrences(of: "Use ", with: "")
            .replacingOccurrences(of: "Switch to ", with: "")
            .replacingOccurrences(of: " now", with: "")
    }

    private var tabBar: some View {
        HStack(spacing: 2) {
            ForEach(TokiTab.allCases) { tab in
                Button {
                    selectedTab = tab
                } label: {
                    Image(systemName: tab.systemImage)
                    .overlay(alignment: .topTrailing) {
                        if tab == .agents, !store.activeAgents.isEmpty {
                            let blocked = store.activeAgents.filter(\.needsInput).count
                            Text("\(blocked > 0 ? blocked : store.activeAgents.count)")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(2)
                                .frame(minWidth: 12, minHeight: 12)
                                .background(blocked > 0 ? Color.red : Color.blue, in: Circle())
                                .offset(x: 8, y: -6)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 26)
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .foregroundStyle(selectedTab == tab ? Color.primary : Color.secondary)
                .background(
                    selectedTab == tab ? Color.accentColor.opacity(0.16) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .help(tab.rawValue)
                .accessibilityLabel(tab.rawValue)
                .accessibilityValue(selectedTab == tab ? "Selected" : "")
                .pointerOnHover()
            }
        }
        .padding(3)
        .frame(maxWidth: .infinity)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityLabel("Toki section")
    }

    private var tabContent: some View {
        Group {
            switch selectedTab {
            case .accounts:
                accountsContent
            case .agents:
                ActiveAgentsPanel(store: store)
            case .analytics:
                SpendAnalyticsPanel(store: store)
            case .events:
                EventPanel(store: store)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // Active accounts first, then exhausted (0% remaining), then errored/not connected.
    private var sortedSnapshots: [AccountSnapshot] {
        let order = Dictionary(store.snapshots.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        return store.snapshots.sorted { a, b in
            let aPriority = accountSortPriority(a)
            let bPriority = accountSortPriority(b)
            if aPriority != bPriority { return aPriority < bPriority }
            let aActivity = latestActivity(for: a)
            let bActivity = latestActivity(for: b)
            if aActivity != bActivity {
                return (aActivity ?? .distantPast) > (bActivity ?? .distantPast)
            }
            return (order[a.id] ?? 0) < (order[b.id] ?? 0)
        }
    }

    private func latestActivity(for snapshot: AccountSnapshot) -> Date? {
        let providers = snapshot.sessionProviders(among: store.snapshots)
        let agentActivity = store.activeAgents
            .filter { providers.contains($0.provider) }
            .compactMap { $0.lastActivity }
            .max()
        let cutoff = Date().addingTimeInterval(-Self.recentActivityWindow)
        return [agentActivity, snapshot.lastActivity].compactMap { $0 }.filter { $0 > cutoff }.max()
    }

    private static let recentActivityWindow: TimeInterval = 7 * 86_400

    private func accountSortPriority(_ snapshot: AccountSnapshot) -> Int {
        if snapshot.isError { return 2 }
        if let ratio = snapshot.remainingRatio, ratio <= 0 { return 1 }
        return 0
    }

    private var accountsContent: some View {
        VStack(spacing: 0) {
            if showsQuotaRings {
                QuotaRingsPanel(snapshots: store.snapshots, quotaWindows: store.preferences.quotaDisplayWindows) {
                    var next = store.preferences
                    next.quotaRingsEnabled = false
                    store.updatePreferences(next)
                }

                Divider()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 2)
            }

            accountList
        }
    }

    private var accountList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                let groups = providerAccountGroups
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        if group.snapshots.count == 1, let snapshot = group.snapshots.first {
                            AccountCard(snapshot: snapshot, store: store) { id in
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                        proxy.scrollTo(id, anchor: .top)
                                    }
                                }
                            }
                            .id(snapshot.id)
                        } else {
                            AccountGroupCard(snapshots: group.snapshots, store: store) { id in
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                        proxy.scrollTo(id, anchor: .top)
                                    }
                                }
                            }
                        }

                        if group.id != groups.last?.id {
                            Divider()
                                .padding(.horizontal, 10)
                                .padding(.vertical, 2)
                        }
                    }
                }
                .padding(.trailing, 8)
            }
            .frame(maxHeight: .infinity)
        }
    }

    // Accounts of one provider are drawn as a single card once there is more than one, so the
    // list groups by provider while keeping the provider's position from its first account.
    private var providerAccountGroups: [AccountGroup] {
        Toki.accountGroups(for: sortedSnapshots)
    }

    private var showsQuotaRings: Bool {
        store.preferences.quotaRingsEnabled
            && selectedTab == .accounts
            && store.snapshots.contains(where: { !$0.isError && $0.remainingRatio != nil })
    }

    private var debugPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "ant.fill")
                    .foregroundStyle(.orange)
                Text("Debug")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange)
                Spacer()
                Button("Clear") {
                    store.debugLog.removeAll()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
                .pointerOnHover()
            }
            if store.debugLog.isEmpty {
                Text("No log entries")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(store.debugLog) { entry in
                            HStack(spacing: 6) {
                                Text(entry.timestamp, format: .dateTime.hour().minute().second())
                                    .font(.system(size: 8, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                Text(entry.message)
                                    .font(.system(size: 9, weight: .regular, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxHeight: 120)
            }
        }
        .padding(8)
        .contentSurface(stroke: .orange)
    }

    private func moreActionRow(
        title: String,
        icon: String,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredMoreAction == title
        return Button {
            showMoreActions = false
            action()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12))
                Spacer(minLength: 0)
            }
            .foregroundStyle(isDestructive ? Color.red : Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                (isDestructive ? Color.red : Color.accentColor).opacity(isHovered ? 0.16 : 0),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hoveredMoreAction = $0 ? title : (hoveredMoreAction == title ? nil : hoveredMoreAction) }
        .pointerOnHover()
    }

}
