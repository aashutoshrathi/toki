import AppKit
import SwiftUI

final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

func popoverStatusFrameIsUsable(
    _ candidate: NSRect,
    screenFrames: [NSRect],
    activationPoint: NSPoint?,
    lastKnownFrame: NSRect?
) -> Bool {
    guard candidate.width > 0, candidate.height > 0,
          let candidateScreen = screenFrames.first(where: { $0.intersects(candidate) }) else {
        return false
    }

    if let activationPoint {
        guard candidateScreen.contains(activationPoint) else { return false }
        // The action came from this button, so its settled horizontal bounds must remain under
        // the click. During an auto-hide reveal AppKit can briefly report a far-left frame on the
        // correct display; checking the display alone cannot distinguish that transient frame.
        return activationPoint.x >= candidate.minX - 12 && activationPoint.x <= candidate.maxX + 12
    }

    // Non-pointer activation has no click to validate against. Retain the old jump guard only
    // within one display; moving the active menu bar to another display is a legitimate jump.
    if let lastKnownFrame,
       let lastScreen = screenFrames.first(where: { $0.intersects(lastKnownFrame) }),
       lastScreen == candidateScreen,
       abs(candidate.midX - lastKnownFrame.midX) > 200 {
        return false
    }
    return true
}

func popoverFallbackAnchorX(
    on screenFrame: NSRect,
    activationPoint: NSPoint?,
    lastKnownFrame: NSRect?
) -> CGFloat {
    let x: CGFloat
    if let activationPoint, screenFrame.contains(activationPoint) {
        x = activationPoint.x
    } else if let lastKnownFrame,
              screenFrame.contains(NSPoint(x: lastKnownFrame.midX, y: lastKnownFrame.midY)) {
        x = lastKnownFrame.midX
    } else {
        x = screenFrame.midX
    }
    return min(max(x, screenFrame.minX + 1), screenFrame.maxX - 1)
}

struct MenuBarRenderInputs {
    let entries: [MenuBarStatusEntry]
    let awaitingInput: Int
    let remoteControlOn: Bool
    let density: MenuBarDensity
}

extension MenuBarRenderInputs: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.awaitingInput == rhs.awaitingInput
            && lhs.remoteControlOn == rhs.remoteControlOn
            && lhs.density == rhs.density
            && lhs.entries.elementsEqual(rhs.entries) { lhs, rhs in
                lhs.provider == rhs.provider
                    && lhs.value == rhs.value
                    && lhs.leadingText == rhs.leadingText
                    && lhs.windowLabel == rhs.windowLabel
                    && lhs.accountLabel == rhs.accountLabel
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, AppUIControlling {
    private var statusItem: NSStatusItem!
    private var statusHostingView: PassthroughHostingView<MenuBarStatusView>?
    private let popover = NSPopover()
    private let store = UsageStore()
    private let updateChecker = UpdateChecker()
    let navigation = MenuNavigation()
    private let instanceLock: InstanceLock?
    private let runtimePaths: RuntimePaths?
    private let launchedInBackground: Bool
    private var ipcServer: UnixSocketServer?
    private var commandRouter: AppCommandRouter?

    init(
        instanceLock: InstanceLock? = nil,
        runtimePaths: RuntimePaths? = nil,
        launchedInBackground: Bool = false
    ) {
        self.instanceLock = instanceLock
        self.runtimePaths = runtimePaths
        self.launchedInBackground = launchedInBackground
        super.init()
        // Before launch finishes, so a click on a waiting-agent notification that launched
        // Toki is delivered here instead of being dropped. The store's first scan seeds
        // its tracker, so the click - not a fresh announcement - is what surfaces the agent.
        NotificationDelivery.installResponseHandler { [weak self] identity in
            guard let self else { return }
            if !self.store.openWaitingAgent(identityRawValue: identity) {
                // The agent is gone, or has not been scanned yet. Showing the Agents tab
                // is the honest landing spot; silently doing nothing would read as a
                // broken notification. The status item does not exist until launch
                // finishes, and presenting against it before then would crash.
                self.navigation.navigate(to: .tab(.agents))
                if self.statusItem != nil {
                    self.presentPopover(retriesRemaining: 6, activationPoint: nil)
                }
            }
        }
    }

    var isPopoverShown: Bool {
        popover.isShown
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let resetPower = store.resetPower, resetPower.needsWakeCleanup else { return .terminateNow }
        Task {
            await resetPower.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        ipcServer?.stop()
        ipcServer = nil
        RemoteControlServer.shared.stop()
        instanceLock?.release()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !popover.isShown {
            presentPopover(retriesRemaining: 6, activationPoint: nil)
        }
        return true
    }

    // A menu-bar (.accessory) app ships no menu bar, so the standard editing shortcuts never reach
    // text fields in the popover. Installing an Edit menu routes Cut/Copy/Paste/Select All to the
    // first responder, which is what makes Cmd+V work in fields like the Tailscale host input.
    private func installEditMenu() {
        let mainMenu = NSMenu()
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DiagnosticLogger.shared.record(.info, component: "app", code: "launched", detail: "version=\(appVersion)")
        NSApp.setActivationPolicy(.accessory)
        // What Accessibility read before anything could grant it. A grant made later is visible
        // to the check but not to the AX connection this process already opened.
        SystemPermissions.recordLaunchState()
        installEditMenu()
        repairLegacyCLISymlinkIfPresent()
        startIPCServer()

        seedPreferredStatusItemPosition()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // A stable name is what makes a position stick. Without one AppKit invents a key per
        // launch order, so dragging Toki somewhere lasted only until the next launch.
        statusItem.autosaveName = Self.statusItemAutosaveName
        updateStatusItem()
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)
        // The menu bar height changes when the main display changes, and the hosting view's
        // frame is set from the button's bounds. Nothing else re-runs that layout when the
        // readout itself is unchanged.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        popover.behavior = .transient
        popover.contentSize = NSSize(width: popoverWidth(), height: popoverHeight())
        let popoverController = NSHostingController(
            rootView: MenuContentView(
                store: store,
                updateChecker: updateChecker,
                navigation: navigation,
                onShowOnboarding: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.showOnboardingWindow()
                }
            )
        )
        // Keep AppKit's hosting layer clear so the popover's native material remains visible.
        popoverController.view.wantsLayer = true
        popoverController.view.layer?.backgroundColor = NSColor.clear.cgColor
        popoverController.view.layer?.isOpaque = false
        popover.contentViewController = popoverController
        popover.delegate = self

        updateChecker.startAutomaticChecks()

        // A fresh install gets the setup window once. Reopening it is the More menu's job, so
        // someone who closes it is not interrupted again on the next launch.
        Task { @MainActor in
            for await needsOnboarding in store.$needsOnboarding.values {
                guard needsOnboarding, !launchedInBackground,
                      !UserDefaults.standard.bool(forKey: Self.hasShownOnboardingWindowKey) else { continue }
                showOnboardingWindow()
            }
        }

        // Two independent publishers, so each is cached and the item rebuilt from both.
        Task { @MainActor in
            for await entries in store.$statusEntries.values {
                // An empty readout is what Logo-only asks for, so it must survive the
                // placeholder that covers a genuinely empty one.
                latestEntries = entries.isEmpty && store.preferences.menuBarMode != .logoOnly
                    ? menuBarPlaceholderEntries()
                    : entries
                updateStatusItem()
            }
        }

        RemoteControlServer.shared.onResetRequest = { [weak store] accountID in
            store?.consumeResetCredit(accountID: accountID)
        }

        RemoteControlServer.shared.onOpenRequest = { [weak store] pid in
            guard let agent = store?.activeAgents.first(where: { $0.processID == pid }) else { return }
            ActiveAgentNavigator.navigate(to: agent)
        }

        RemoteControlServer.shared.onRefreshAgentsRequest = { [weak store] in
            store?.refreshActiveAgents()
        }

        // The phone gets the same readings from the same publisher, so the two can't drift apart.
        Task { @MainActor in
            for await snapshots in store.$snapshots.values {
                RemoteControlServer.shared.updateUsage(snapshots)
                railController?.update(snapshots: snapshots, quotaWindows: store.preferences.quotaDisplayWindows)
            }
        }

        Task { @MainActor in
            for await preferences in store.$preferences.values {
                RemoteControlServer.shared.updatePreferences(preferences)
            }
        }

        Task { @MainActor in
            for await agents in store.$activeAgents.values {
                agentsAwaitingInput = agents.filter(\.needsInput).count
                RemoteControlServer.shared.updateActiveAgents(agents)
                updateStatusItem()
            }
        }

        Task { @MainActor in
            for await preferences in store.$preferences.values {
                notchController?.update(placement: preferences.notchPlacement)
                notchController?.update(density: preferences.menuBarDensity)
                applyNotchMode(enabled: preferences.notchModeEnabled)
                applyRailMode(enabled: preferences.railModeEnabled)
            }
        }

        Task { @MainActor in
            for await _ in RemoteControlServer.shared.$isRunning.values {
                updateStatusItem()
            }
        }
    }

    private var latestEntries: [MenuBarStatusEntry] = menuBarPlaceholderEntries()
    private var agentsAwaitingInput = 0
    private var latestContentWidth: CGFloat = 0
    private var notchController: NotchWindowController?
    private var railController: RailWindowController?
    private let onboardingWindow = OnboardingWindowController.make()
    private static let hasShownOnboardingWindowKey = "hasShownOnboardingWindow"

    private func showOnboardingWindow() {
        UserDefaults.standard.set(true, forKey: Self.hasShownOnboardingWindowKey)
        onboardingWindow.show(store: store)
    }

    // Replaces the status item rather than duplicating it. With no notch the toggle is a
    // no-op, so the app can never end up with no visible surface.
    private func applyNotchMode(enabled: Bool) {
        let active = enabled && NotchWindowController.isSupported
        if active {
            if notchController == nil {
                notchController = NotchWindowController(
                    entries: latestEntries,
                    awaitingInput: agentsAwaitingInput,
                    contentWidth: latestContentWidth,
                    placement: store.preferences.notchPlacement,
                    density: store.preferences.menuBarDensity,
                    onClick: { [weak self] in self?.togglePopover() }
                )
            }
            // Only give up the status item once the panel is confirmed on screen.
            if notchController?.show() == true {
                statusItem.isVisible = false
                return
            }
            notchController = nil
            statusItem.isVisible = true
            DiagnosticLogger.shared.record(.warning, component: "notch", code: "fell_back_to_menu_bar")
        } else {
            notchController?.hide()
            notchController = nil
            statusItem.isVisible = true
        }
        updateStatusItem()
    }

    // Independent of notch mode: the rail anchors to the screen edge, so the two can be on at
    // once and neither replaces the status item the way notch mode does.
    private func applyRailMode(enabled: Bool) {
        guard enabled else {
            railController?.invalidate()
            railController = nil
            return
        }
        if railController == nil {
            railController = RailWindowController(
                snapshots: store.snapshots,
                quotaWindows: store.preferences.quotaDisplayWindows,
                onClick: { [weak self] in self?.togglePopover() }
            )
        }
        railController?.update(snapshots: store.snapshots, quotaWindows: store.preferences.quotaDisplayWindows)
    }

    private func startIPCServer() {
        guard let paths = runtimePaths ?? (try? RuntimeDirectory.resolve()) else { return }
        let router = AppCommandRouter(
            store: store,
            updateChecker: updateChecker,
            remoteServer: .shared,
            uiController: self,
            operationsURL: paths.operationsURL
        )
        commandRouter = router
        let server = UnixSocketServer(socketURL: paths.socketURL) { data in
            await router.handleRawFrame(data)
        }
        do {
            try server.start()
            ipcServer = server
            DiagnosticLogger.shared.record(.info, component: "ipc", code: "listening", detail: paths.socketURL.path)
        } catch {
            DiagnosticLogger.shared.record(.error, component: "ipc", code: "start_failed", detail: diagnosticErrorDetail(error))
        }
    }

    func openDestination(_ destination: MenuDestination) async -> (opened: Bool, destination: String, errorCode: String?, errorMessage: String?) {
        if case .setup = destination {
            if popover.isShown { popover.performClose(nil) }
            showOnboardingWindow()
            return (true, "setup", nil, nil)
        }
        if store.needsOnboarding {
            if case .tab(let tab) = destination, tab != .accounts {
                return (false, navigation.currentDestinationName, "setup_required", "Toki has no connected accounts yet. Run `toki open setup` or `toki open settings`.")
            }
        }
        navigation.navigate(to: destination)
        if !popover.isShown {
            presentPopover(retriesRemaining: 6, activationPoint: nil)
            store.refresh(keepsExistingSnapshots: true, minimumRefreshInterval: 60)
            store.rescanProviders()
            let deadline = Date().addingTimeInterval(0.8)
            while !popover.isShown && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.contentViewController?.view.window?.makeKey()
        }
        return (popover.isShown, navigation.currentDestinationName, nil, nil)
    }

    func togglePopoverFromCLI() async -> Bool {
        if popover.isShown {
            popover.performClose(nil)
            return false
        }
        presentPopover(retriesRemaining: 6, activationPoint: nil)
        store.refresh(keepsExistingSnapshots: true, minimumRefreshInterval: 60)
        store.rescanProviders()
        let deadline = Date().addingTimeInterval(0.8)
        while !popover.isShown && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        return popover.isShown
    }

    func closePopoverFromCLI() -> Bool {
        if popover.isShown {
            popover.performClose(nil)
        }
        return !popover.isShown
    }

    func highlightStatusItemFromCLI() -> Bool {
        guard let button = statusItem?.button else { return false }
        button.highlight(true)
        Task { @MainActor [weak button] in
            try? await Task.sleep(for: .milliseconds(900))
            button?.highlight(false)
        }
        return true
    }

    func quitAppFromCLI() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            NSApp.terminate(nil)
        }
    }

    private func repairLegacyCLISymlinkIfPresent() {
        guard let executableURL = Bundle.main.executableURL else { return }
        let legacyPath = "/usr/local/bin/toki"
        let inspected = CLILinkManager.inspect(linkPath: legacyPath, currentExecutable: executableURL.path)
        guard inspected.exists,
              inspected.isSymlink,
              inspected.pointsToTokiBundle,
              !inspected.brewOwned,
              !inspected.pointsToCurrentExecutable else { return }
        _ = try? CLILinkManager.install(binDir: "/usr/local/bin", executablePath: executableURL.path)
    }

    private static let statusItemAutosaveName = "toki-status-item"

    // macOS keeps third-party status items in their own region, to the left of the system ones
    // (Control Center, clock, battery). Nothing an app can call puts it among those, so the
    // furthest right Toki can sit is the right-hand end of the third-party region, immediately
    // before them - which is what a preferred position of 0 asks for.
    //
    // AppKit reads this default when the item is created, so it has to be written first. Only
    // seeded when absent: once the item exists AppKit owns the key, and overwriting it on every
    // launch would drag Toki back rightwards every time someone moved it.
    private func seedPreferredStatusItemPosition() {
        let key = "NSStatusItem Preferred Position \(Self.statusItemAutosaveName)"
        guard UserDefaults.standard.object(forKey: key) == nil else { return }
        UserDefaults.standard.set(0, forKey: key)
    }

    private func updateStatusItem() {
        let inputs = MenuBarRenderInputs(
            entries: latestEntries,
            awaitingInput: agentsAwaitingInput,
            remoteControlOn: RemoteControlServer.shared.isRunning,
            density: store.preferences.menuBarDensity
        )
        guard let button = statusItem.button else { return }
        guard lastMenuBarRenderInputs != inputs else { return }
        lastMenuBarRenderInputs = inputs
        let content = MenuBarStatusView(entries: inputs.entries, awaitingInput: inputs.awaitingInput,
                                        remoteControlOn: inputs.remoteControlOn,
                                        density: inputs.density)
        // One segment per provider means the readout can only name a percentage. With more
        // than one Codex home signed in, the tooltip is the only place the account that
        // segment belongs to can be read off without opening the popover.
        let accounts = latestEntries.compactMap { entry -> String? in
            guard let label = entry.accountLabel, !label.isEmpty else { return nil }
            return "\(entry.provider.displayName) \u{2014} \(label)"
        }
        button.toolTip = accounts.isEmpty ? "Toki" : accounts.joined(separator: "\n")
        let hostingView: PassthroughHostingView<MenuBarStatusView>
        if let existing = statusHostingView {
            existing.rootView = content
            hostingView = existing
        } else {
            hostingView = PassthroughHostingView(rootView: content)
            hostingView.translatesAutoresizingMaskIntoConstraints = false
            // `appearance` is deliberately left nil so the view inherits the menu bar's, not
            // the app's - they disagree in full screen, where the bar is dark in light mode.
            button.addSubview(hostingView)
            statusHostingView = hostingView
        }

        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize
        // The floor exists to stop a mid-refresh empty readout from collapsing the item to a
        // dead zero-width click target. It has to sit below the width of the smallest thing we
        // ever draw, or Logo-only and Compact pay for room they never use - which is the whole
        // point of picking them.
        let width = max(26, ceil(fittingSize.width) + 6)

        // The notch panel shows the same readout, so it reuses this measurement.
        latestContentWidth = ceil(fittingSize.width)
        notchController?.update(
            entries: latestEntries,
            awaitingInput: agentsAwaitingInput,
            contentWidth: latestContentWidth
        )

        // The popover anchors to this button, so resizing while it is open drags it. Content
        // still refreshes; only the geometry waits until the popover closes.
        guard !popover.isShown else {
            hasDeferredStatusResize = hasDeferredStatusResize || width != statusItem.length
            return
        }

        hasDeferredStatusResize = false
        statusItem.length = width
        statusItem.button?.title = ""
        statusItem.button?.image = nil
        hostingView.frame = NSRect(x: 3, y: 0, width: width - 6, height: button.bounds.height)
    }

    private var hasDeferredStatusResize = false
    private var lastMenuBarRenderInputs: MenuBarRenderInputs?

    @objc private func screenParametersDidChange() {
        lastMenuBarRenderInputs = nil
        updateStatusItem()
    }

    @objc private func togglePopover() {
        guard statusItem.button != nil else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            // Anchoring immediately can race the status bar's layout pass, and NSPopover then
            // falls back to the screen corner. Defer and retry until the button has a position.
            presentPopover(retriesRemaining: 6, activationPoint: currentPointerActivationPoint())
            store.refresh(keepsExistingSnapshots: true, minimumRefreshInterval: 60)
            store.rescanProviders()
        }
    }

    private func currentPointerActivationPoint() -> NSPoint? {
        guard let event = NSApp.currentEvent else { return nil }
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp:
            return NSEvent.mouseLocation
        default:
            return nil
        }
    }

    // Waits for the button to report a real on-screen position; falls back to a transient
    // anchor window if it never does (hidden behind the notch, or in the overflow menu).
    private func presentPopover(retriesRemaining: Int, activationPoint: NSPoint?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // In notch mode the status item is hidden, so the panel is the anchor.
            if let controller = self.notchController, let anchor = controller.anchorView, anchor.window != nil {
                // The pill, not the window: it can rest to one side of the notch.
                self.popover.show(relativeTo: controller.anchorRect, of: anchor, preferredEdge: .minY)
                self.configurePopoverBackdrop()
                self.popover.contentViewController?.view.window?.makeKey()
                return
            }
            guard let button = self.statusItem.button else { return }
            if self.hasValidScreenPosition(button, activationPoint: activationPoint) {
                self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                self.configurePopoverBackdrop()
                self.popover.contentViewController?.view.window?.makeKey()
            } else if retriesRemaining > 0 {
                // 40ms is long enough to let a menu-bar reveal animation advance without the
                // click feeling laggy across the handful of retries.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                    self?.presentPopover(
                        retriesRemaining: retriesRemaining - 1,
                        activationPoint: activationPoint
                    )
                }
            } else {
                self.showFallbackPopover(activationPoint: activationPoint)
            }
        }
    }

    // The status item's last settled on-screen frame, used both to reject a bad transient
    // position and to anchor the fallback near the icon rather than the screen's centre.
    private var lastKnownStatusFrame: NSRect?

    // `bounds` stays non-empty even off-screen, so convert and require a real display.
    private func hasValidScreenPosition(_ button: NSStatusBarButton, activationPoint: NSPoint?) -> Bool {
        guard !button.bounds.isEmpty, let window = button.window else { return false }
        let screenRect = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard popoverStatusFrameIsUsable(
            screenRect,
            screenFrames: NSScreen.screens.map(\.frame),
            activationPoint: activationPoint,
            lastKnownFrame: lastKnownStatusFrame
        ) else { return false }
        lastKnownStatusFrame = screenRect
        return true
    }

    // A 1x1 click-through window parked under the menu bar, used only when the status item
    // has no reachable position.
    private lazy var fallbackAnchorWindow: NSWindow = {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: .borderless, backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.level = .statusBar
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        return window
    }()

    private func showFallbackPopover(activationPoint: NSPoint?) {
        // Use the original click even if the pointer moved while the status bar was settling.
        let referencePoint = activationPoint ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(referencePoint) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen, let anchorView = fallbackAnchorWindow.contentView else { return }

        // A last-known frame from another display is stale for this click. Clamping its global x
        // into this screen would pin the popover to an unrelated edge.
        let anchorX = popoverFallbackAnchorX(
            on: screen.frame,
            activationPoint: activationPoint,
            lastKnownFrame: lastKnownStatusFrame
        )
        let origin = NSPoint(x: anchorX, y: screen.visibleFrame.maxY - 1)
        fallbackAnchorWindow.setFrame(NSRect(origin: origin, size: NSSize(width: 1, height: 1)), display: false)
        fallbackAnchorWindow.orderFrontRegardless()

        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
        configurePopoverBackdrop()
        popover.contentViewController?.view.window?.makeKey()
        DiagnosticLogger.shared.record(.warning, component: "app", code: "popover_fallback_anchor")
    }

    private func configurePopoverBackdrop() {
        guard let contentView = popover.contentViewController?.view else { return }
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        contentView.layer?.isOpaque = false

        // The popover's system-owned NSVisualEffectView remains responsible for blur,
        // vibrancy, accessibility contrast, and active/inactive appearance.
        contentView.window?.isOpaque = false
        contentView.window?.backgroundColor = .clear
    }

    func popoverDidShow(_ notification: Notification) {
        store.setAgentPopoverVisible(true)
    }

    // Tear the transient anchor down so it never lingers invisibly.
    func popoverDidClose(_ notification: Notification) {
        store.setAgentPopoverVisible(false)
        fallbackAnchorWindow.orderOut(nil)

        if hasDeferredStatusResize {
            lastMenuBarRenderInputs = nil
            updateStatusItem()
        }
    }
}
