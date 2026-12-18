import XCTest
@testable import Toki

// The guide's copy and placement are the parts that can be wrong without a Mac in front of
// you: the list name changes with the OS, and a panel clamped to the wrong screen points at
// nothing. Both are pure, so they are tested here.
final class PermissionGuideTests: XCTestCase {
    private let macOS14 = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
    private let macOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
    private let macOS27_3 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)

    func testAccessibilityListNameFollowsTheOSRename() {
        XCTAssertEqual(
            PermissionGuideCopy.listName(for: .accessibility, version: macOS14),
            "Accessibility"
        )
        XCTAssertEqual(
            PermissionGuideCopy.listName(for: .accessibility, version: macOS27),
            "Device Control and Data Access"
        )
        XCTAssertEqual(
            PermissionGuideCopy.listName(for: .accessibility, version: macOS27_3),
            "System & App Protection Override"
        )
    }

    // macOS 27.3's list refuses a dropped tile; offering one there would be a dead end.
    func testDraggingIsOfferedOnlyWhereSystemSettingsAcceptsATile() {
        XCTAssertTrue(PermissionGuideCopy.dragSupported(for: .accessibility, version: macOS14))
        XCTAssertTrue(PermissionGuideCopy.dragSupported(for: .accessibility, version: macOS27))
        XCTAssertFalse(PermissionGuideCopy.dragSupported(for: .accessibility, version: macOS27_3))
    }

    func testInstructionNamesTheAppAndTheList() {
        let text = PermissionGuideCopy.instruction(appName: "Toki", kind: .accessibility, version: macOS14)
        XCTAssertTrue(text.contains("Drag Toki"))
        XCTAssertTrue(text.contains("Accessibility"))
    }

    func testProtectedInstructionAsksForThePlusControlInstead() {
        let text = PermissionGuideCopy.instruction(appName: "Toki", kind: .accessibility, version: macOS27_3)
        XCTAssertTrue(text.contains("add Toki with +"))
        XCTAssertTrue(text.contains("System & App Protection Override"))
    }

    func testPanelSitsInsideTheBottomRightOfSettings() {
        let settings = NSRect(x: 100, y: 100, width: 800, height: 600)
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = PermissionGuideLayout.panelOrigin(
            settingsFrame: settings,
            panelSize: NSSize(width: 480, height: 116),
            visibleFrame: visible,
            belowWindow: false
        )
        XCTAssertEqual(origin.x, settings.maxX - 480 - 16)
        XCTAssertEqual(origin.y, settings.minY + 16)
    }

    func testPanelIsClampedToTheVisibleScreen() {
        let settings = NSRect(x: 0, y: 0, width: 800, height: 600)
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = PermissionGuideLayout.panelOrigin(
            settingsFrame: settings,
            panelSize: NSSize(width: 480, height: 116),
            visibleFrame: visible,
            belowWindow: false
        )
        XCTAssertGreaterThanOrEqual(origin.x, visible.minX + 8)
        XCTAssertGreaterThanOrEqual(origin.y, visible.minY + 8)
    }

    // A list that no longer takes a tile gets the panel below the window, clear of the pane's
    // own + control.
    func testNonDraggableGuideSitsBelowSettingsWhenThereIsRoom() {
        let settings = NSRect(x: 100, y: 300, width: 800, height: 500)
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = PermissionGuideLayout.panelOrigin(
            settingsFrame: settings,
            panelSize: NSSize(width: 480, height: 60),
            visibleFrame: visible,
            belowWindow: true
        )
        XCTAssertEqual(origin.y, settings.minY - 60 - 16)
    }

    // No room below: the panel goes above rather than off the bottom of the screen.
    func testNonDraggableGuideFallsBackAboveSettings() {
        let settings = NSRect(x: 100, y: 40, width: 800, height: 500)
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = PermissionGuideLayout.panelOrigin(
            settingsFrame: settings,
            panelSize: NSSize(width: 480, height: 60),
            visibleFrame: visible,
            belowWindow: true
        )
        XCTAssertEqual(origin.y, settings.maxY + 16)
    }
}
