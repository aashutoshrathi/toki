import Foundation

enum ProviderScanDisposition: Equatable {
    case persistConnectable
    case activateLocalUsage
    case noAction
}

func providerScanDisposition(
    detected: [DetectedProvider],
    isConnected: (DetectedProvider) -> Bool,
    configIsNil: Bool,
    needsOnboarding: Bool
) -> ProviderScanDisposition {
    let newProviders = detected.filter { !isConnected($0) }
    if newProviders.contains(where: \.isConnectable) { return .persistConnectable }
    if configIsNil, needsOnboarding, newProviders.contains(where: { !$0.isConnectable }) {
        return .activateLocalUsage
    }
    return .noAction
}

func detectedProviderIsConnected(
    _ detected: DetectedProvider,
    snapshotProviders: Set<Provider>,
    accounts: [AccountConfig]
) -> Bool {
    guard detected.provider == .codex, let candidate = detected.makeAccount?() else {
        return snapshotProviders.contains(detected.provider)
    }
    return accounts.contains { $0.provider == .codex && CodexAppServerClient.sameHome($0, candidate) }
}

extension UsageStore {
    // True when there's nothing to lose by showing the connect wizard: no config.json yet,
    // or one that decodes fine but simply has no accounts. A config.json that exists and
    // decodes but is invalid for any other reason (e.g. duplicate account ids) - or doesn't decode
    // at all - is a real error; connect() would still fail its own validate() call there, so
    // showing Connect buttons would be a dead end. Those cases fall through to the normal
    // error banner instead (config stays nil, needsOnboarding is false).
    //
    // Computed once per reloadConfig() and cached in the stored property above rather than
    // recomputed as a view-body computed property - it does synchronous disk I/O + JSON
    // decoding, which shouldn't run on every SwiftUI re-render.
    private func computeNeedsOnboarding() -> Bool {
        guard FileManager.default.fileExists(atPath: ConfigLoader.path) else { return true }
        return ConfigLoader.loadRawIfParsable()?.accounts.isEmpty ?? false
    }

    func reloadConfig() {
        // Any fetch already in flight was started against the previous config. Bumping the
        // generation makes it discard its result instead of writing stale snapshots back.
        configGeneration &+= 1
        // Before anything that can write: saved state has to be in memory first, or a save from
        // either branch below persists the initializer's empty defaults over the real file and
        // takes accounts, events, history and the running session with it. A machine with no
        // config.json - which is permanent for local-only providers, since nothing ever writes
        // one - takes the failure branch on every single launch, so this is not a corner.
        usageState = StateLoader.load()
        syncPublishedState()
        do {
            config = try ConfigLoader.load()
            setNeedsOnboarding(false)
            applyScheduledResets()
            configError = nil
            snapshots = config?.accounts.map(AccountSnapshot.loading) ?? []
            updateDerivedState(for: snapshots)
            scheduleRefresh()
            refresh(keepsExistingSnapshots: true, minimumRefreshInterval: 60, queueIfBusy: true)
        } catch {
            DiagnosticLogger.shared.record(.error, component: "config", code: "load_failed", detail: diagnosticErrorDetail(error))
            config = nil
            let needsOnboarding = computeNeedsOnboarding()
            setNeedsOnboarding(needsOnboarding)
            snapshots = []
            updateDerivedState(for: snapshots)
            scheduleExpiringResetCheck(at: Date())
            // The onboarding state (missing/empty config) is expected, not an error - don't
            // show a scary "Missing config" message for it. Genuinely broken configs still do.
            if needsOnboarding {
                configError = nil
                rescanProviders()
            } else {
                configError = error.localizedDescription
            }
        }
    }

    // Re-probes for newly installed/authenticated CLIs every time the popover opens, so
    // e.g. signing into Codex - or connecting Grok for the first time - after Toki
    // launched doesn't require a restart. Runs regardless of needsOnboarding: someone
    // might start with just Claude and pick up Codex, Grok, etc. later. Anything
    // detected that's connectable gets added automatically (see connectDetected) -
    // there's no separate manual "Add account" step to trigger it.
    func rescanProviders() {
        startProviderScan()
    }

    // A machine with a Claude Code account already connected has been past the Keychain dialog
    // long ago; holding the read back there would only stop a newly signed-in Claude Code from
    // being picked up. A local-only install has no Claude account and must not inherit permission
    // just because onboarding ended - that is what made the first popover open read Keychain
    // before the checklist asked. The setup checklist reads this too, so the row cannot claim a
    // state the scan doesn't actually honour.
    var allowsKeychainReads: Bool {
        preferences.keychainReadsApproved
            || config?.accounts.contains(where: {
                $0.provider == .claudeCode && $0.claudeKeychainBacked == true
            }) == true
    }

    @discardableResult
    func startProviderScan() -> Task<Void, Never> {
        if let existing = providerScanTask { return existing }
        isScanningProviders = true
        let allowsKeychain = allowsKeychainReads
        let accounts = config?.accounts ?? []
        let task = Task { [weak self] in
            let detected = await ProviderDetection.scan(allowsKeychain: allowsKeychain, accounts: accounts)
            guard let self else { return }
            self.detectedProviders = detected
            self.isScanningProviders = false
            self.providerScanTask = nil
            self.connectDetected(detected)
        }
        providerScanTask = task
        return task
    }

    // The setup checklist's Keychain step: remember the answer, then look straight away so the
    // dialog appears while the user is still looking at the row that asked for it. Awaits the
    // scan, so a checklist asking for everything can put up one dialog at a time.
    func approveKeychainReads() async {
        var next = preferences
        next.keychainReadsApproved = true
        updatePreferences(next)
        // A scan started before the approval was recorded ran under the old answer, so it has to
        // finish before a new one can be started - otherwise this call collides with it, returns
        // immediately, and the Keychain is never read even though the row says it was.
        await providerScanTask?.value
        await startProviderScan().value
    }

    func completeSetupChecklist(_ completed: Bool = true) {
        var next = preferences
        next.setupChecklistCompleted = completed
        updatePreferences(next)
    }

    // detectedProviders minus anything already connected (through config.json, matched by
    // Codex home for Codex, or auto-detected like OpenCode) - only ever non-empty for a
    // moment between a scan finding something and connectDetected writing it, or for
    // local-only providers with no makeAccount that never get written at all.
    var addableProviders: [DetectedProvider] {
        detectedProviders.filter { !isConnected($0) }
    }

    private func isConnected(_ detected: DetectedProvider) -> Bool {
        detectedProviderIsConnected(
            detected,
            snapshotProviders: Set(snapshots.map(\.provider)),
            accounts: config?.accounts ?? []
        )
    }

    // Auto-adds newly detected connectable providers. On a fresh install with only
    // local-history providers, installs an empty config in memory so UsageFetcher can
    // surface its synthetic accounts without creating config.json on disk.
    private func connectDetected(_ detected: [DetectedProvider]) {
        switch providerScanDisposition(
            detected: detected,
            isConnected: isConnected,
            configIsNil: config == nil,
            needsOnboarding: needsOnboarding
        ) {
        case .persistConnectable:
            let newAccounts = detected.compactMap { candidate -> AccountConfig? in
                guard candidate.isConnectable, !isConnected(candidate) else { return nil }
                return candidate.makeAccount?()
            }
            guard !newAccounts.isEmpty else { return }
            connect(newAccounts)
        case .activateLocalUsage:
            configGeneration &+= 1
            config = AppConfig(refreshMinutes: nil, accountLabels: nil, accounts: [], aiInstructions: nil)
            setNeedsOnboarding(false)
            configError = nil
            // Match the successful config-load path before refresh can persist state;
            // otherwise a configless local-only launch would overwrite saved user state
            // with the UsageStore initializer's defaults.
            usageState = StateLoader.load()
            syncPublishedState()
            scheduleRefresh()
            refresh(keepsExistingSnapshots: true, minimumRefreshInterval: 60, queueIfBusy: true)
        case .noAction:
            return
        }
    }

    // Appends detected accounts to config.json (creating it if this is a fresh install)
    // and reloads. Accounts already present for the same provider+id are skipped.
    //
    // config is nil for ANY load failure, including the exact onboarding case of a file
    // that decodes fine but has no accounts yet - that's safe to build on top of via
    // loadRawIfParsable(). A file that exists but doesn't decode at all must not be
    // silently replaced with a blank one (data loss), so that case alone is refused.
    func connect(_ accounts: [AccountConfig]) {
        var next: AppConfig
        if let config {
            next = config
        } else if let parsed = ConfigLoader.loadRawIfParsable() {
            next = parsed
        } else if !FileManager.default.fileExists(atPath: ConfigLoader.path) {
            next = AppConfig(refreshMinutes: nil, accountLabels: nil, accounts: [], aiInstructions: nil)
        } else {
            configError = "\(ConfigLoader.path) exists but couldn't be parsed - fix or replace it with the config editor before connecting."
            return
        }
        // Dedupe on bare id, not provider+id: ConfigLoader.validate() now requires ids to
        // be unique across the whole config, not just per provider, so skipping only
        // provider+id matches here could still append an id that's already taken under a
        // different provider (e.g. a manual account someone happened to id "codex") and
        // fail validate() below - turning a working connect into an opaque error.
        var existingIDs = Set(next.accounts.map(\.id))
        let previousCount = next.accounts.count
        for account in accounts {
            guard !existingIDs.contains(account.id) else { continue }
            next.accounts.append(account)
            existingIDs.insert(account.id)
        }
        guard next.accounts.count > previousCount else {
            return
        }
        do {
            try ConfigLoader.validate(next)
            try ConfigLoader.save(next)
            reloadConfig()
        } catch {
            DiagnosticLogger.shared.record(.error, component: "config", code: "connect_failed", detail: diagnosticErrorDetail(error))
            configError = "Could not connect account: \(error.localizedDescription)"
        }
    }

    func applyScheduledResets() {
        guard let config else { return }
        var changed = false
        for account in config.accounts where account.provider.isConsumerTracked {
            guard let resetEveryHours = account.resetEveryHours, resetEveryHours > 0 else { continue }
            let currentState = usageState.accounts[account.id]
            let anchor = currentState?.lastResetAt ?? resetAnchorDate(for: account) ?? Date()
            let elapsed = Date().timeIntervalSince(anchor)
            let window = resetEveryHours * 3600
            if elapsed >= window {
                let windowsElapsed = floor(elapsed / window)
                let nextAnchor = anchor.addingTimeInterval(windowsElapsed * window)
                usageState.accounts[account.id] = AccountUsageState(used: 0, lastResetAt: nextAnchor)
                changed = true
            }
        }
        if changed {
            StateLoader.save(usageState)
        }
    }
}
