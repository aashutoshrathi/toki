import AppKit
import ApplicationServices

/// A permission whose System Settings list accepts an app dragged into it.
///
/// Toki only needs Accessibility today, but the guide is written around a kind so a future
/// Screen Recording or Microphone flow can reuse the same panel instead of growing a second one.
enum PermissionGuideKind: String, CaseIterable {
    case accessibility
}

/// The copy and capability rules behind the guide, kept pure so they can be tested without a
/// Mac that has System Settings open.
enum PermissionGuideCopy {
    /// What System Settings calls the list. macOS 27 renamed Accessibility twice, and the
    /// rename is the difference between an instruction that matches the window and one that
    /// sends someone looking for a list that is not there.
    static func listName(for kind: PermissionGuideKind, version: OperatingSystemVersion) -> String {
        switch kind {
        case .accessibility:
            if atLeast(version, major: 27, minor: 3) {
                return "System & App Protection Override"
            }
            if atLeast(version, major: 27, minor: 0) {
                return "Device Control and Data Access"
            }
            return "Accessibility"
        }
    }

    /// Whether the list takes a dropped app tile. macOS 27.3's System & App Protection
    /// Override refuses drops and adds apps with its own + control instead.
    static func dragSupported(for kind: PermissionGuideKind, version: OperatingSystemVersion) -> Bool {
        switch kind {
        case .accessibility:
            return !atLeast(version, major: 27, minor: 3)
        }
    }

    static func instruction(appName: String, kind: PermissionGuideKind, version: OperatingSystemVersion) -> String {
        let list = listName(for: kind, version: version)
        if dragSupported(for: kind, version: version) {
            return "↑  Drag \(appName) into the \(list) list above"
        }
        return "Click the Privacy & Security notification, or add \(appName) with + in \(list)"
    }

    private static func atLeast(_ version: OperatingSystemVersion, major: Int, minor: Int) -> Bool {
        (version.majorVersion, version.minorVersion) >= (major, minor)
    }
}

/// Where the guide panel sits relative to the System Settings window.
enum PermissionGuideLayout {
    /// Inside the bottom-right of the Settings window, where the list is above the panel and
    /// the arrow points at it. A list that no longer takes a tile gets the panel below the
    /// window instead, so it never covers the pane's own + control.
    static func panelOrigin(
        settingsFrame: NSRect,
        panelSize: NSSize,
        visibleFrame: NSRect,
        belowWindow: Bool
    ) -> NSPoint {
        let margin: CGFloat = 16
        var x: CGFloat
        var y: CGFloat
        if belowWindow {
            x = settingsFrame.midX - panelSize.width / 2
            y = settingsFrame.minY - panelSize.height - margin
            if y < visibleFrame.minY + 8 {
                y = settingsFrame.maxY + margin
            }
        } else {
            x = settingsFrame.maxX - panelSize.width - margin
            y = settingsFrame.minY + margin
        }

        let minX = visibleFrame.minX + 8
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - 8)
        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - panelSize.height - 8)
        x = min(max(x, minX), maxX)
        y = min(max(y, minY), maxY)
        return NSPoint(x: x, y: y)
    }
}

/// Opens System Settings at one permission and floats a guide beside it: the app as a tile
/// that can be dragged into the list, an arrow saying where it goes, and a poll that closes
/// the guide once the grant lands.
///
/// This exists because the old flow opened the pane and left someone to find Toki in a list
/// that may not contain it yet. Dragging the app in is the step macOS actually accepts, and
/// the guide is what makes that step visible.
@MainActor
final class PermissionGuideController {
    static let shared = PermissionGuideController()

    private var panel: NSPanel?
    private var activeKind: PermissionGuideKind?
    private var settingsURL: URL?
    private var pollTask: Task<Void, Never>?
    /// A Settings window that has not appeared yet is still launching; one that was seen and
    /// then vanished was closed, which is the only case worth reopening.
    private var sawSettingsWindow = false
    private var reopens = 0
    private static let reopenLimit = 2

    private init() {}

    var isShowing: Bool { panel != nil }

    func showAccessibility() {
        show(.accessibility)
    }

    func show(_ kind: PermissionGuideKind) {
        close()
        activeKind = kind
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let listName = PermissionGuideCopy.listName(for: kind, version: version)
        let draggable = PermissionGuideCopy.dragSupported(for: kind, version: version)
        let url = Self.settingsURL(for: kind)
        settingsURL = url
        openSettings(url)

        // A development binary has no bundle for System Settings to list, so the pane is the
        // whole guide. Opening it is still better than a tile that cannot be dropped.
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension.lowercased() == "app" else {
            DiagnosticLogger.shared.record(
                .info,
                component: "permissions",
                code: "guide_no_bundle",
                detail: "kind=\(kind.rawValue)"
            )
            return
        }

        let appName = Self.appName(for: bundleURL)
        let instruction = PermissionGuideCopy.instruction(appName: appName, kind: kind, version: version)
        let size = panelSize(instruction: instruction, draggable: draggable)
        let panel = makePanel(size: size)
        panel.contentView = makeContent(
            size: size,
            instruction: instruction,
            draggable: draggable,
            bundleURL: bundleURL,
            appName: appName
        )
        self.panel = panel
        // The first tick positions the panel once System Settings has a window. Showing it
        // before that would flash it at the screen's origin while the pane is still launching.
        startPolling()
        DiagnosticLogger.shared.record(
            .info,
            component: "permissions",
            code: "guide_opened",
            detail: "kind=\(kind.rawValue) list=\(listName) draggable=\(draggable)"
        )
    }

    func close() {
        pollTask?.cancel()
        pollTask = nil
        panel?.orderOut(nil)
        panel = nil
        activeKind = nil
        settingsURL = nil
        sawSettingsWindow = false
        reopens = 0
    }

    // MARK: - Panel

    /// The draggable guide is a fixed row with room for the tile. The compact one sizes itself
    /// to its sentence, because a truncated instruction is worse than no instruction.
    private func panelSize(instruction: String, draggable: Bool) -> NSSize {
        guard !draggable else { return NSSize(width: 480, height: 116) }
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let textWidth = (instruction as NSString).size(withAttributes: [.font: font]).width
        let maxWidth = (NSScreen.main?.visibleFrame.width ?? 1440) - 32
        return NSSize(width: min(max(ceil(textWidth) + 36, 320), maxWidth), height: 60)
    }

    private func makePanel(size: NSSize) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        return panel
    }

    private func makeContent(
        size: NSSize,
        instruction: String,
        draggable: Bool,
        bundleURL: URL,
        appName: String
    ) -> NSView {
        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 20
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor

        let label = NSTextField(labelWithString: instruction)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(
            x: 18,
            y: draggable ? 73 : 18,
            width: size.width - 36,
            height: 24
        )
        effect.addSubview(label)

        if draggable {
            let dragView = PermissionDragView(
                frame: NSRect(x: 18, y: 17, width: size.width - 36, height: 44),
                bundleURL: bundleURL,
                appName: appName
            )
            effect.addSubview(dragView)
        }
        return effect
    }

    // MARK: - Polling

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.tick() { return }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    /// One read of the world. Returns true when the guide is finished and the loop can stop.
    private func tick() -> Bool {
        guard let panel, let kind = activeKind else {
            close()
            return true
        }

        if permissionGranted(kind) {
            DiagnosticLogger.shared.record(
                .info,
                component: "permissions",
                code: "guide_granted",
                detail: "kind=\(kind.rawValue)"
            )
            close()
            return true
        }

        guard let frame = settingsWindowFrame() else {
            // Settings is still launching. Wait for it rather than deciding it was closed.
            if !sawSettingsWindow { return false }
            panel.orderOut(nil)
            if settingsWindowExists() { return false }
            // Closed with the permission still missing: bring the pane back, but only a
            // couple of times. After that the guide has said what it can and gets out of the way.
            guard let url = settingsURL, reopens < Self.reopenLimit else {
                close()
                return true
            }
            reopens += 1
            sawSettingsWindow = false
            openSettings(url)
            return false
        }

        sawSettingsWindow = true
        guard settingsFrontmost() else {
            // Another app is in front of Settings: the guide points at nothing from there and
            // must not float over what the person is doing. It returns when Settings does.
            panel.orderOut(nil)
            return false
        }

        let visible = screen(containing: frame)?.visibleFrame ?? NSScreen.main?.visibleFrame ?? frame
        let below = !PermissionGuideCopy.dragSupported(
            for: kind,
            version: ProcessInfo.processInfo.operatingSystemVersion
        )
        panel.setFrameOrigin(PermissionGuideLayout.panelOrigin(
            settingsFrame: frame,
            panelSize: panel.frame.size,
            visibleFrame: visible,
            belowWindow: below
        ))
        panel.orderFrontRegardless()
        return false
    }

    private func permissionGranted(_ kind: PermissionGuideKind) -> Bool {
        switch kind {
        case .accessibility:
            return AXIsProcessTrusted()
        }
    }

    // MARK: - System Settings

    private static func settingsURL(for kind: PermissionGuideKind) -> URL {
        let anchor: String
        switch kind {
        case .accessibility:
            anchor = "Privacy_Accessibility"
        }
        return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)")!
    }

    private func openSettings(_ url: URL) {
        if NSWorkspace.shared.open(url) { return }
        // The modern pane URL is the one macOS 13+ understands; the old one is a fallback for
        // a system that answers only the legacy scheme.
        if let legacy = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(legacy)
        }
    }

    private func settingsWindowFrame() -> NSRect? {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        var best = CGRect.null
        for window in windows {
            guard let owner = window[kCGWindowOwnerName as String] as? String,
                  owner == "System Settings" || owner == "System Preferences",
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.width >= 300, frame.height >= 200 else { continue }
            if best.isNull || frame.width * frame.height > best.width * best.height {
                best = frame
            }
        }
        return best.isNull ? nil : appKitFrame(best)
    }

    /// Whether Settings still has a real window anywhere, on another Space or minimized
    /// included, rather than having been closed.
    private func settingsWindowExists() -> Bool {
        guard let settings = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.systempreferences")
            .first else { return false }
        let pid = settings.processIdentifier
        guard let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return windows.contains { window in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else {
                return false
            }
            return frame.width >= 300 && frame.height >= 200
        }
    }

    private func settingsFrontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences"
    }

    private func screen(containing frame: NSRect) -> NSScreen? {
        NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main
    }

    /// Quartz window bounds are top-left based; AppKit's are bottom-left based.
    private func appKitFrame(_ frame: CGRect) -> NSRect {
        guard let primary = NSScreen.screens.first else { return frame }
        return NSRect(
            x: frame.origin.x,
            y: primary.frame.height - frame.origin.y - frame.height,
            width: frame.width,
            height: frame.height
        )
    }

    private static func appName(for bundleURL: URL) -> String {
        let name = FileManager.default.displayName(atPath: bundleURL.path)
        let trimmed = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
        return trimmed.isEmpty ? "Toki" : trimmed
    }
}

/// The app as System Settings will list it: icon and name, draggable as a file URL.
private final class PermissionDragView: NSView, NSDraggingSource {
    private let bundleURL: URL
    private let appIcon: NSImage
    private let appName: String
    private var mouseDownEvent: NSEvent?

    init(frame: NSRect, bundleURL: URL, appName: String) {
        self.bundleURL = bundleURL
        self.appName = appName
        let icon = NSWorkspace.shared.icon(forFile: bundleURL.path)
        icon.size = NSSize(width: 32, height: 32)
        self.appIcon = icon
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let background = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        NSColor(white: dark ? 0.18 : 0.89, alpha: 1).setFill()
        background.fill()
        NSColor(white: dark ? 1 : 0, alpha: 0.10).setStroke()
        background.lineWidth = 1
        background.stroke()

        appIcon.draw(in: NSRect(x: 10, y: 6, width: 32, height: 32))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor(white: dark ? 0.94 : 0.12, alpha: 1)
        ]
        (appName as NSString).draw(at: NSPoint(x: 52, y: 14), withAttributes: attributes)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
    }

    override func mouseDragged(with event: NSEvent) {
        guard let mouseDownEvent else { return }
        let dx = event.locationInWindow.x - mouseDownEvent.locationInWindow.x
        let dy = event.locationInWindow.y - mouseDownEvent.locationInWindow.y
        guard hypot(dx, dy) >= 3 else { return }

        let item = NSDraggingItem(pasteboardWriter: bundleURL as NSURL)
        if let representation = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: representation)
            let snapshot = NSImage(size: bounds.size)
            snapshot.addRepresentation(representation)
            item.setDraggingFrame(bounds, contents: snapshot)
        }

        let session = beginDraggingSession(with: [item], event: mouseDownEvent, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
        self.mouseDownEvent = nil
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }
}
