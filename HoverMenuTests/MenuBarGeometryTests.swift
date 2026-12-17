import XCTest
@testable import HoverMenu

final class MenuBarGeometryTests: XCTestCase {
    private let notchedPrimary = ScreenMetrics(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 874), // 38pt menu bar
        auxiliaryTopLeftArea: CGRect(x: 0, y: 944, width: 660, height: 38),
        auxiliaryTopRightArea: CGRect(x: 852, y: 944, width: 660, height: 38)
    )

    private let externalRightDisplay = ScreenMetrics(
        frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1415) // 25pt menu bar
    )

    private let fullScreenDisplay = ScreenMetrics(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 982) // 0pt visible menu bar
    )

    func testScreenContainingSelectsCorrectMonitorIncludingTopEdge() {
        let screens = [notchedPrimary, externalRightDisplay]

        XCTAssertEqual(
            MenuBarGeometry.screenContaining(point: CGPoint(x: 500, y: 982), screens: screens),
            notchedPrimary
        )
        XCTAssertEqual(
            MenuBarGeometry.screenContaining(point: CGPoint(x: 2000, y: 1430), screens: screens),
            externalRightDisplay
        )
        XCTAssertNil(
            MenuBarGeometry.screenContaining(point: CGPoint(x: -10, y: 500), screens: screens)
        )
    }

    func testIsPointInMenuBarExcludesHardwareNotchAndHiddenMenuBars() {
        // Left & right of notch on 38pt notched menu bar: y in [944, 982]
        XCTAssertTrue(MenuBarGeometry.isPointInMenuBar(CGPoint(x: 200, y: 960), screen: notchedPrimary))
        XCTAssertTrue(MenuBarGeometry.isPointInMenuBar(CGPoint(x: 1200, y: 982), screen: notchedPrimary))
        XCTAssertFalse(MenuBarGeometry.isPointInMenuBar(CGPoint(x: 200, y: 943.9), screen: notchedPrimary))

        // Inside center notch cutout [660.1 .. 851.9] must NOT trigger
        XCTAssertFalse(MenuBarGeometry.isPointInMenuBar(CGPoint(x: 756, y: 965), screen: notchedPrimary))

        // Non-notched external display spans full top strip
        XCTAssertTrue(MenuBarGeometry.isPointInMenuBar(CGPoint(x: 2792, y: 1430), screen: externalRightDisplay))

        // Fullscreen / auto-hidden menu bar (height == 0) must not trigger even at maxY
        XCTAssertFalse(MenuBarGeometry.isPointInMenuBar(CGPoint(x: 200, y: 982), screen: fullScreenDisplay))
    }

    func testRightMenuBarAndNotchRangeHelpers() {
        XCTAssertEqual(notchedPrimary.notchGapHorizontalRange, 660...852)
        XCTAssertNil(externalRightDisplay.notchGapHorizontalRange)

        XCTAssertFalse(MenuBarGeometry.isPointInRightMenuBar(CGPoint(x: 100, y: 960), screen: notchedPrimary))
        XCTAssertTrue(MenuBarGeometry.isPointInRightMenuBar(CGPoint(x: 1200, y: 960), screen: notchedPrimary))
    }

    func testPrimaryScreenHeightUsesZeroOriginScreen() {
        let screens = [externalRightDisplay, notchedPrimary]
        XCTAssertEqual(MenuBarGeometry.primaryScreenHeight(from: screens), 982)
    }

    func testCGPointConversionAcrossPrimaryAndStackedMonitors() {
        let primaryTop = MenuBarGeometry.cgPoint(
            fromAppKit: CGPoint(x: 756, y: 972),
            primaryScreenHeight: 982
        )
        XCTAssertEqual(primaryTop, CGPoint(x: 756, y: 10))

        let upperDisplayPoint = MenuBarGeometry.cgPoint(
            fromAppKit: CGPoint(x: 300, y: 1400),
            primaryScreenHeight: 982
        )
        XCTAssertEqual(upperDisplayPoint, CGPoint(x: 300, y: -418))
    }

    func testShouldSuppressRetriggerWithinRadius() {
        let last = CGPoint(x: 100, y: 960)
        XCTAssertFalse(MenuBarGeometry.shouldSuppressRetrigger(currentPoint: last, lastTriggerLocation: nil))
        XCTAssertTrue(MenuBarGeometry.shouldSuppressRetrigger(currentPoint: CGPoint(x: 111, y: 960), lastTriggerLocation: last))
        XCTAssertFalse(MenuBarGeometry.shouldSuppressRetrigger(currentPoint: CGPoint(x: 112, y: 960), lastTriggerLocation: last))
    }

    func testShouldResetHoverTimerOnlyOutsideJitterRadius() {
        let pending = CGPoint(x: 200, y: 960)
        XCTAssertTrue(MenuBarGeometry.shouldResetHoverTimer(currentPoint: pending, pendingHoverLocation: nil))
        XCTAssertFalse(MenuBarGeometry.shouldResetHoverTimer(currentPoint: CGPoint(x: 202, y: 963), pendingHoverLocation: pending))
        XCTAssertTrue(MenuBarGeometry.shouldResetHoverTimer(currentPoint: CGPoint(x: 204, y: 960), pendingHoverLocation: pending))
    }

    func testOpenMenuAndPopoverWindowsDetectsMenusAndPopoversWhileIgnoringFadingAndNotch() {
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String
        let onscreenKey = kCGWindowIsOnscreen as String
        let ownerKey = kCGWindowOwnerName as String
        let pidKey = kCGWindowOwnerPID as String
        let numberKey = kCGWindowNumber as String

        let windows: [[String: Any]] = [
            // Normal menu bar strip (height 38) -> ignored
            [numberKey: 1, ownerKey: "Window Server", pidKey: 10, layerKey: 24, alphaKey: 1.0,
             boundsKey: ["X": 0.0, "Y": 0.0, "Width": 1512.0, "Height": 38.0]],
            // Fading menu -> ignored
            [numberKey: 2, ownerKey: "DoubleThink", pidKey: 20, layerKey: 101, alphaKey: 0.65,
             boundsKey: ["X": 1200.0, "Y": 38.0, "Width": 180.0, "Height": 90.0]],
            // Offscreen menu -> ignored
            [numberKey: 3, ownerKey: "Finder", pidKey: 30, layerKey: 101, onscreenKey: false, alphaKey: 1.0,
             boundsKey: ["X": 100.0, "Y": 38.0, "Width": 200.0, "Height": 300.0]],
            // Notch-centered expanded drawer -> ignored
            [numberKey: 4, ownerKey: "Vorssaint", pidKey: 40, layerKey: 25, alphaKey: 1.0,
             boundsKey: ["X": 620.0, "Y": 0.0, "Width": 272.0, "Height": 180.0]],
            // Live third-party popover -> detected
            [numberKey: 5, ownerKey: "Antigravity", pidKey: 50, layerKey: 25, alphaKey: 1.0,
             boundsKey: ["X": 1080.0, "Y": 38.0, "Width": 260.0, "Height": 180.0]],
            // Live popup menu -> detected
            [numberKey: 6, ownerKey: "LM Studio", pidKey: 60, layerKey: 101, alphaKey: 1.0,
             boundsKey: ["X": 1140.0, "Y": 38.0, "Width": 220.0, "Height": 200.0]]
        ]

        let open = MenuBarGeometry.openMenuAndPopoverWindows(
            in: windows,
            popupMenuLayer: 101,
            statusLayer: 25,
            menuBarHeight: 38,
            notchGapHorizontalRange: notchedPrimary.notchGapHorizontalRange
        )

        XCTAssertEqual(open.map(\.ownerName), ["Antigravity", "LM Studio"])
    }

    func testShouldSkipClickForOpenMenusRespectsAppleNativeSwitchingOnly() {
        let appleOpen = [OpenMenuWindow(
            windowID: 1,
            ownerName: "Control Center",
            ownerPID: 100,
            layer: 101,
            bounds: CGRect(x: 1400, y: 38, width: 250, height: 300)
        )]
        let thirdPartyOpen = [OpenMenuWindow(
            windowID: 2,
            ownerName: "Antigravity",
            ownerPID: 200,
            layer: 25,
            bounds: CGRect(x: 1100, y: 38, width: 250, height: 180)
        )]

        // Left side always skips when a menu is open
        XCTAssertTrue(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: appleOpen,
            isInRightMenuBar: false,
            isCursorOverAppleRightItem: false
        ))

        // Right side: Apple open + hovering over Apple icon -> skip for native switching
        XCTAssertTrue(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: appleOpen,
            isInRightMenuBar: true,
            isCursorOverAppleRightItem: true
        ))

        // Right side: Apple open + hovering over third-party icon -> allow switch click
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: appleOpen,
            isInRightMenuBar: true,
            isCursorOverAppleRightItem: false
        ))

        // Right side: third-party open + hovering over another icon -> allow switch click
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: thirdPartyOpen,
            isInRightMenuBar: true,
            isCursorOverAppleRightItem: false
        ))
    }

    func testIsPointOverExpandedOverlayProtectsNotchDrawersAndPopovers() {
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String

        let windows: [[String: Any]] = [
            // Normal menu bar strip (height == 38): should NOT block
            [layerKey: 25, alphaKey: 1.0, boundsKey: ["X": 0.0, "Y": 0.0, "Width": 1920.0, "Height": 38.0]],
            // Expanded notch drawer (height == 160 > 38 + 4)
            [layerKey: 25, alphaKey: 1.0, boundsKey: ["X": 700.0, "Y": 0.0, "Width": 520.0, "Height": 160.0]]
        ]

        XCTAssertTrue(
            MenuBarGeometry.isPointOverExpandedOverlay(
                cgPoint: CGPoint(x: 750, y: 20),
                in: windows,
                minimumLayer: 25,
                menuBarHeight: 38
            )
        )
        XCTAssertFalse(
            MenuBarGeometry.isPointOverExpandedOverlay(
                cgPoint: CGPoint(x: 1500, y: 20),
                in: windows,
                minimumLayer: 25,
                menuBarHeight: 38
            )
        )
    }

    func testFollowUpDecisionHandlesClosedPreviousAndNewMenus() {
        let oldMenu = OpenMenuWindow(
            windowID: 10,
            ownerName: "Antigravity",
            ownerPID: 200,
            layer: 25,
            bounds: CGRect(x: 1100, y: 38, width: 250, height: 180)
        )
        let newMenu = OpenMenuWindow(
            windowID: 20,
            ownerName: "LM Studio",
            ownerPID: 300,
            layer: 101,
            bounds: CGRect(x: 1150, y: 38, width: 220, height: 200)
        )
        let prev: Set<CGWindowID> = [10]

        XCTAssertEqual(
            MenuBarGeometry.followUpDecision(openMenus: [newMenu], previousWindowIDs: prev, remainingWaitAttempts: 3),
            .abort
        )
        XCTAssertEqual(
            MenuBarGeometry.followUpDecision(openMenus: [], previousWindowIDs: prev, remainingWaitAttempts: 3),
            .openNow
        )
        XCTAssertEqual(
            MenuBarGeometry.followUpDecision(openMenus: [oldMenu], previousWindowIDs: prev, remainingWaitAttempts: 2),
            .waitForPreviousMenuToClose
        )
        XCTAssertEqual(
            MenuBarGeometry.followUpDecision(openMenus: [oldMenu], previousWindowIDs: prev, remainingWaitAttempts: 0),
            .abort
        )
    }
}
