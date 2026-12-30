import AppKit
import Combine
import Foundation

@MainActor
final class UsageStore: ObservableObject {
    @Published var snapshots: [AccountSnapshot] = []
    @Published var lastUpdated: Date?
    @Published var configError: String?
    @Published var debugMode = false
    // Masks emails and org identifiers across the UI so screenshots and demos can be shared
    // without leaking PII. Transient by design - it resets on relaunch so the app never
    // quietly stays redacted.
    @Published var hidesSensitiveInfo = false
    @Published var debugLog: [DebugLogEntry] = []
    @Published var preferences = AppPreferences()
    @Published var events: [TokiEvent] = []
    @Published var history: [UsageHistoryEntry] = []
    @Published var session: SessionState?
    @Published var activeAgents: [ActiveAgent] = []
    @Published var dailyActivity: [DailyActivity] = []
    /// Last loaded local spend totals (Pi/OpenCode/Sarvam/fx), cached at store
    /// level so the Analytics tab renders them immediately on open and
    /// revalidates behind them. The panel view itself is recreated on every
    /// tab switch, so view state could never hold this. See
    /// UsageStore+Analytics.swift.
    @Published var localSpendSnapshot: LocalSpendSnapshot?
    @Published var isLoadingLocalSpend = false
    /// Providers whose session history could not be read on the last scan.
    @Published var unreadableActivityProviders: [Provider] = []
    @Published var aiInsight: UsageInsight?
    @Published var isGeneratingInsight = false
    @Published var recommendation = SmartRecommendation(
        title: "Loading",
        detail: "Checking account quota.",
        accountID: nil,
        switchTarget: nil,
        switchCommand: nil,
        severity: .neutral
    )
    @Published var statusEntries: [MenuBarStatusEntry] = menuBarPlaceholderEntries()
    @Published var serviceStatuses: [Provider: ServiceStatus] = [:]
    @Published var detectedProviders: [DetectedProvider] = []
    @Published var isScanningProviders = false
    @Published private(set) var needsOnboarding = false
    @Published var resettingAccountIDs: Set<String> = []
    @Published private(set) var isNetworkAvailable = true

    // Not private(set): these are written from UsageStore+*.swift extensions in other
    // files, and Swift's `private`/`private(set)` is scoped to the declaring file, not
    // the type - a same-type extension in a different file can't assign through it.
    // Nothing outside UsageStore reads or writes these; the boundary is convention here,
    // not the compiler.
    var config: AppConfig?
    var usageState = UsageState()
    var timer: Timer?
    // Published: the header refresh button shows a spinner and disables itself off this.
    @Published var isRefreshing = false
    // Published: the Agents panel's refresh button shows a spinner and disables itself off this.
    @Published var isScanningAgents = false
    // Published: the heatmap shows a loading state off this, so the view has to observe it.
    @Published var isScanningActivity = false
    var dailyActivityScannedAt: Date?
    // Published: the Analytics spend header shows "Updated HH:mm" off this.
    @Published var localSpendLoadedAt: Date?
    var localSpendLoadedProviders: Set<Provider> = []
    /// Bumped whenever the published history actually changes, so memoised
    /// history aggregates can key on it instead of re-scanning the array.
    var historyVersion = 0
    var quotaChartCache: [QuotaChartCacheKey: CachedQuotaChart] = [:]
    var eventGeneration = 0
    var insightGeneration = 0
    /// Last status read back from macOS, so the checklist can report it without asking again.
    /// nil until something has looked.
    var notificationAuthorization: NotificationAuthorization?
    var agentTimer: Timer?
    /// Which agents were already waiting at the last scan, so a notification fires on the
    /// transition into waiting rather than on every scan that finds them still there.
    var agentAttentionTracker = AgentAttentionTracker()
    @Published var agentPopoverVisible = false
    var agentRefreshAfterCurrent = false
    let agentScan: @MainActor () async -> [ActiveAgent]
    let localSpendLoader: @MainActor (Set<Provider>) async -> LocalSpendSnapshot
    let agentRemoteControlIsRunning: @MainActor () -> Bool
    // The store owns this subscription; its weak capture does not keep the store alive.
    var agentRemoteControlCancellable: AnyCancellable?
    // The provider scan in flight, so a caller that needs a fresh one can wait for it rather than
    // colliding with it and silently doing nothing.
    var providerScanTask: Task<Void, Never>?
    let connectivityMonitor = ConnectivityMonitor()
    var connectivityGeneration = 0
    var configGeneration = 0
    var refreshAfterReconnect = false
    var refreshAfterCurrent = false
    /// When a manual reset was requested, keyed by account. A refresh that started before the
    /// reset must not auto-redeem against the pre-reset snapshot it is about to write back.
    var manualResetAt: [String: Date] = [:]
    var manualResetCompletedAt: [String: Date] = [:]
    var manualResetPending: Set<String> = []
    var throttledManualResets: Set<String> = []
    /// Last non-error quota reading per row, so a loading/error refresh does not look like
    /// the account recovered and re-fire the low-quota alert.
    var lastValidRatios: [String: Double] = [:]
    var expiringResetTimer: Timer?
    var expiringRedeems: [String: Date] = [:]
    let resetPower: ResetPowerController?
    var wakeSubscription: AnyCancellable?
    @Published var resetWakeStatus: ResetWakeStatus?
    var autoRedeemRetryTimes: [AutoRedeemRetryKey: Date] = [:]
    var resetPreflightBackoff: [String: Date] = [:]
    var serviceStatusCheckedAt: Date?
    var isCheckingServiceStatus = false

    init(
        agentScan: @escaping @MainActor () async -> [ActiveAgent] = { await ActiveAgentScanner.scan() },
        agentRemoteControlIsRunning: (@MainActor () -> Bool)? = nil,
        localSpendLoader: (@MainActor (Set<Provider>) async -> LocalSpendSnapshot)? = nil,
        startsAutomatically: Bool = true
    ) {
        self.agentScan = agentScan
        self.localSpendLoader = localSpendLoader ?? { providers in
            await SpendReportService.loadLocalTotals(providers: providers)
        }
        self.agentRemoteControlIsRunning = agentRemoteControlIsRunning ?? { RemoteControlServer.shared.isRunning }
        resetPower = startsAutomatically ? ResetPowerController() : nil
        guard startsAutomatically else { return }
        reloadConfig()
        scheduleAgentRefresh()
        refreshActiveAgents()
        agentRemoteControlCancellable = RemoteControlServer.shared.$isRunning
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleAgentRefresh()
                }
            }
        connectivityMonitor.start { [weak self] isAvailable in
            Task { @MainActor [weak self] in
                self?.connectivityDidChange(isAvailable: isAvailable)
            }
        }
        wakeSubscription = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshResetsAfterWake() }
            }
    }

    var refreshInterval: TimeInterval {
        TimeInterval(max(config?.refreshMinutes ?? 5, 1) * 60)
    }

    func scheduleRefresh() {
        timer?.invalidate()
        let interval = refreshInterval
        let scheduled = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(keepsExistingSnapshots: true) }
        }
        // Slack lets macOS batch this wakeup with other work; a quota refresh
        // landing seconds late is invisible.
        scheduled.tolerance = TimerCoalescing.tolerance(forInterval: interval)
        timer = scheduled
    }

    func connectivityDidChange(isAvailable: Bool) {
        guard isNetworkAvailable != isAvailable else { return }
        isNetworkAvailable = isAvailable
        connectivityGeneration &+= 1

        if !isAvailable {
            logDebug("Internet connection unavailable - keeping last successful usage")
            DiagnosticLogger.shared.record(.info, component: "connectivity", code: "offline")
            return
        }

        logDebug("Internet connection restored - refreshing usage")
        DiagnosticLogger.shared.record(.info, component: "connectivity", code: "restored")
        if isRefreshing {
            refreshAfterReconnect = true
        } else {
            refresh(keepsExistingSnapshots: true, minimumRefreshInterval: 0)
        }
    }

    func syncPublishedState() {
        // Guarded assignments: publishing an identical array still invalidates
        // every observing view, and this runs on paths (event recording,
        // refresh) that often change only one of these.
        if preferences != usageState.preferences {
            preferences = usageState.preferences
        }
        let sortedEvents = NewestFirst.sorted(usageState.events) { $0.timestamp }
        if events != sortedEvents {
            events = sortedEvents
        }
        let sortedHistory = NewestFirst.sorted(usageState.history) { $0.timestamp }
        if history != sortedHistory {
            history = sortedHistory
            historyVersion += 1
        }
        if session != usageState.session {
            session = usageState.session
        }
    }

    func setNeedsOnboarding(_ value: Bool) {
        needsOnboarding = value
        // Remember that this install started from nothing, so the first-run checklist can survive
        // connecting an account - that is the moment onboarding ends and the permissions the app
        // actually needs start mattering. An existing install never sets this and never sees it;
        // its checklist lives in Settings.
        if value, !preferences.setupChecklistStarted {
            var next = preferences
            next.setupChecklistStarted = true
            updatePreferences(next)
        }
    }
}
