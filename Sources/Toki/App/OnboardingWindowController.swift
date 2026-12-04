import AppKit
import SwiftUI

/// The first-run window: connect an account, work through the permission checklist, and get
/// out of the way. It is a real window rather than a popover because setup is a task with
/// several steps, and a menu-bar popover closes the moment someone clicks System Settings.
@MainActor
final class OnboardingWindowController: NSWindowController {
    static func make() -> OnboardingWindowController {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 680),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Set up Toki"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace]
        window.center()
        return OnboardingWindowController(window: window)
    }

    func show(store: UsageStore) {
        guard let window else { return }
        window.contentView = NSHostingView(
            rootView: OnboardingWindowView(store: store) { [weak self] in
                self?.close()
            }
        )
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
