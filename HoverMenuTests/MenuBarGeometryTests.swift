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
        XCTAssertTrue(MenuBarGeometry.shouldSuppressRetrigger(currentPoint: CGPoint(x: 109, y: 960), lastTriggerLocation: last))
        XCTAssertFalse(MenuBarGeometry.shouldSuppressRetrigger(currentPoint: CGPoint(x: 110, y: 960), lastTriggerLocation: last))
    }

    func testShouldResetHoverTimerOnlyOutsideJitterRadius() {
        let pending = CGPoint(x: 200, y: 960)
        XCTAssertTrue(MenuBarGeometry.shouldResetHoverTimer(currentPoint: pending, pendingHoverLocation: nil))
        XCTAssertFalse(MenuBarGeometry.shouldResetHoverTimer(currentPoint: CGPoint(x: 202, y: 962), pendingHoverLocation: pending))
        XCTAssertTrue(MenuBarGeometry.shouldResetHoverTimer(currentPoint: CGPoint(x: 203, y: 960), pendingHoverLocation: pending))

        // With 4pt jitter radius on unmapped targets
        XCTAssertFalse(MenuBarGeometry.shouldResetHoverTimer(currentPoint: CGPoint(x: 203, y: 960), pendingHoverLocation: pending, jitterRadius: 4))
        XCTAssertTrue(MenuBarGeometry.shouldResetHoverTimer(currentPoint: CGPoint(x: 204, y: 960), pendingHoverLocation: pending, jitterRadius: 4))

        // Sweeping continuously inside the same known status item (e.g. 128px Clock) must NOT reset timer
        let clock = MenuBarStatusItem(rect: CGRect(x: 1772, y: 0, width: 128, height: 38), isAppleItem: true, ownerPID: 1108)
        XCTAssertFalse(MenuBarGeometry.shouldResetHoverTimer(
            currentPoint: CGPoint(x: 1850, y: 1224),
            pendingHoverLocation: CGPoint(x: 1785, y: 1224),
            currentItem: clock,
            pendingItem: clock,
            jitterRadius: 4
        ))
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

        // Left side skips ONLY when a left-side popup menu is open (not when only a right-side menu/popover is open)
        let leftOpen = [OpenMenuWindow(
            windowID: 3,
            ownerName: "Safari",
            ownerPID: 300,
            layer: 101,
            bounds: CGRect(x: 120, y: 38, width: 220, height: 260)
        )]
        XCTAssertTrue(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: leftOpen,
            isInRightMenuBar: false,
            isCursorOverAppleRightItem: false,
            rightAreaMinX: 1064,
            screenWidth: 1920
        ))
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: appleOpen,
            isInRightMenuBar: false,
            isCursorOverAppleRightItem: false,
            rightAreaMinX: 1064,
            screenWidth: 1920
        ))
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: thirdPartyOpen,
            isInRightMenuBar: false,
            isCursorOverAppleRightItem: false,
            rightAreaMinX: 1064,
            screenWidth: 1920
        ))

        // Right side: Control Center / Apple open + hovering over another Apple icon (Wi-Fi/Battery/Clock) -> click to dismiss/switch
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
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

    func testIsPointOverExpandedOverlayIgnoresSpecifiedWindowsLowAlphaAndOffscreen() {
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String
        let onscreenKey = kCGWindowIsOnscreen as String
        let numberKey = kCGWindowNumber as String

        let windows: [[String: Any]] = [
            // Ignored by windowID
            [numberKey: 99, layerKey: 25, alphaKey: 1.0, boundsKey: ["X": 700.0, "Y": 0.0, "Width": 300.0, "Height": 200.0]],
            // Nearly transparent -> ignored
            [numberKey: 100, layerKey: 25, alphaKey: 0.1, boundsKey: ["X": 1050.0, "Y": 0.0, "Width": 200.0, "Height": 200.0]],
            // Offscreen -> ignored
            [numberKey: 101, layerKey: 25, onscreenKey: false, alphaKey: 1.0, boundsKey: ["X": 1300.0, "Y": 0.0, "Width": 200.0, "Height": 200.0]],
            // Active semi-transparent overlay -> blocks
            [numberKey: 102, layerKey: 25, alphaKey: 0.5, boundsKey: ["X": 1550.0, "Y": 0.0, "Width": 200.0, "Height": 200.0]]
        ]

        XCTAssertFalse(MenuBarGeometry.isPointOverExpandedOverlay(
            cgPoint: CGPoint(x: 800, y: 20),
            in: windows,
            minimumLayer: 25,
            menuBarHeight: 38,
            ignoringWindowIDs: [99]
        ))
        XCTAssertFalse(MenuBarGeometry.isPointOverExpandedOverlay(
            cgPoint: CGPoint(x: 1100, y: 20),
            in: windows,
            minimumLayer: 25,
            menuBarHeight: 38
        ))
        XCTAssertFalse(MenuBarGeometry.isPointOverExpandedOverlay(
            cgPoint: CGPoint(x: 1350, y: 20),
            in: windows,
            minimumLayer: 25,
            menuBarHeight: 38
        ))
        XCTAssertTrue(MenuBarGeometry.isPointOverExpandedOverlay(
            cgPoint: CGPoint(x: 1600, y: 20),
            in: windows,
            minimumLayer: 25,
            menuBarHeight: 38
        ))
        // Full-screen overlay >= statusLayer (e.g. YouTube fullscreen/Space backdrop) must not block clicks
        let fullScreenOverlay: [[String: Any]] = [
            [layerKey: 25, alphaKey: 1.0, boundsKey: ["X": 0.0, "Y": 0.0, "Width": 1920.0, "Height": 1243.0]]
        ]
        XCTAssertFalse(MenuBarGeometry.isPointOverExpandedOverlay(
            cgPoint: CGPoint(x: 220, y: 18),
            in: fullScreenOverlay,
            minimumLayer: 25,
            menuBarHeight: 38,
            screenWidth: 1920
        ))
    }

    func testScreenMetricsEdgeCasesAndNonNotchedRightMenuBar() {
        let invalidNotchOrder = ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 944),
            auxiliaryTopLeftArea: CGRect(x: 0, y: 944, width: 800, height: 38),
            auxiliaryTopRightArea: CGRect(x: 750, y: 944, width: 762, height: 38)
        )
        XCTAssertNil(invalidNotchOrder.notchGapHorizontalRange)

        let emptyAux = ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 990),
            auxiliaryTopLeftArea: .zero,
            auxiliaryTopRightArea: .zero
        )
        XCTAssertNil(emptyAux.notchGapHorizontalRange)
        XCTAssertEqual(emptyAux.menuBarHeight, 0)

        // Non-notched external display (1512 .. 4072, midX = 2792)
        XCTAssertFalse(MenuBarGeometry.isPointInRightMenuBar(CGPoint(x: 2791.9, y: 1430), screen: externalRightDisplay))
        XCTAssertTrue(MenuBarGeometry.isPointInRightMenuBar(CGPoint(x: 2792, y: 1430), screen: externalRightDisplay))

        XCTAssertNil(MenuBarGeometry.primaryScreenHeight(from: []))
        XCTAssertEqual(MenuBarGeometry.primaryScreenHeight(from: [externalRightDisplay]), 1440)
    }

    func testShouldSkipClickForOpenMenusHandlesEmptyAndMixedOwners() {
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: [],
            isInRightMenuBar: false,
            isCursorOverAppleRightItem: false
        ))
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: [],
            isInRightMenuBar: true,
            isCursorOverAppleRightItem: true
        ))

        let mixed = [
            OpenMenuWindow(windowID: 1, ownerName: "LM Studio", ownerPID: 100, layer: 101,
                           bounds: CGRect(x: 1100, y: 38, width: 200, height: 200)),
            OpenMenuWindow(windowID: 2, ownerName: "MenuBarAgent", ownerPID: 200, layer: 101,
                           bounds: CGRect(x: 1600, y: 38, width: 200, height: 200))
        ]
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: mixed,
            isInRightMenuBar: true,
            isCursorOverAppleRightItem: true
        ))
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: mixed,
            isInRightMenuBar: true,
            isCursorOverAppleRightItem: false
        ))
    }

    func testBug1NonNSMenuFloatingPopoversAndNotificationCenterDrawerDetection() {
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String
        let ownerKey = kCGWindowOwnerName as String
        let pidKey = kCGWindowOwnerPID as String
        let numberKey = kCGWindowNumber as String

        let windows: [[String: Any]] = [
            // Fullscreen Notification Center backdrop (must be ignored!)
            [numberKey: 1, ownerKey: "Notification Center", pidKey: 799, layerKey: 23, alphaKey: 1.0,
             boundsKey: ["X": 0.0, "Y": 0.0, "Width": 1920.0, "Height": 1243.0]],
            // Right-side floating SwiftUI popover (layer 3)
            [numberKey: 2, ownerKey: "Notes", pidKey: 800, layerKey: 3, alphaKey: 1.0,
             boundsKey: ["X": 1300.0, "Y": 40.0, "Width": 280.0, "Height": 240.0]],
            // Notification Center drawer (non-fullscreen)
            [numberKey: 3, ownerKey: "Notification Center", pidKey: 799, layerKey: 23, alphaKey: 1.0,
             boundsKey: ["X": 1520.0, "Y": 38.0, "Width": 380.0, "Height": 900.0]],
            // Ordinary left-side floating palette (must NOT be treated as right-side menu)
            [numberKey: 4, ownerKey: "Finder", pidKey: 801, layerKey: 3, alphaKey: 1.0,
             boundsKey: ["X": 80.0, "Y": 45.0, "Width": 220.0, "Height": 300.0]],
            // Floating utility panel on the lower-right or wide companion window (e.g. Ask Gemini) must be ignored
            [numberKey: 5, ownerKey: "Gemini", pidKey: 802, layerKey: 3, alphaKey: 1.0,
             boundsKey: ["X": 1480.0, "Y": 820.0, "Width": 380.0, "Height": 360.0]],
            [numberKey: 6, ownerKey: "Gemini", pidKey: 802, layerKey: 3, alphaKey: 1.0,
             boundsKey: ["X": 400.0, "Y": 50.0, "Width": 720.0, "Height": 300.0]],
            // Notification banner toast (short height) or offscreen sliding drawer must NOT count as open Notification Center
            [numberKey: 7, ownerKey: "Notification Center", pidKey: 799, layerKey: 23, alphaKey: 1.0,
             boundsKey: ["X": 1540.0, "Y": 48.0, "Width": 340.0, "Height": 100.0]],
            [numberKey: 8, ownerKey: "Notification Center", pidKey: 799, layerKey: 23, alphaKey: 1.0,
             boundsKey: ["X": 1918.0, "Y": 38.0, "Width": 380.0, "Height": 900.0]]
        ]

        let open = MenuBarGeometry.openMenuAndPopoverWindows(
            in: windows,
            popupMenuLayer: 101,
            statusLayer: 25,
            floatingLayer: 3,
            menuBarHeight: 38,
            screenWidth: 1920,
            rightAreaMinX: 1064,
            notchGapHorizontalRange: 856...1064
        )

        XCTAssertEqual(open.map(\.ownerName), ["Notes", "Notification Center"])
    }

    func testFadingWindowAndTopRightHotCornerDetection() {
        let numberKey = kCGWindowNumber as String
        let layerKey = kCGWindowLayer as String
        let onscreenKey = kCGWindowIsOnscreen as String
        let alphaKey = kCGWindowAlpha as String
        let ownerKey = kCGWindowOwnerName as String
        let pidKey = kCGWindowOwnerPID as String
        let boundsKey = kCGWindowBounds as String

        let windows: [[String: Any]] = [
            [numberKey: 10, layerKey: 25, onscreenKey: true, alphaKey: 0.55],
            [numberKey: 11, layerKey: 25, onscreenKey: true, alphaKey: 0.12],
            [numberKey: 12, layerKey: 101, onscreenKey: true, alphaKey: 0.35]
        ]

        XCTAssertTrue(MenuBarGeometry.isAnyWindowVisibleOrFading(windowIDs: [10], in: windows, minimumAlpha: 0.2))
        XCTAssertFalse(MenuBarGeometry.isAnyWindowVisibleOrFading(windowIDs: [11], in: windows, minimumAlpha: 0.2))
        XCTAssertFalse(MenuBarGeometry.isAnyWindowVisibleOrFading(windowIDs: [99], in: windows, minimumAlpha: 0.2))
        XCTAssertTrue(MenuBarGeometry.isAnyWindowVisibleOrFading(
            windowIDs: [12],
            in: windows,
            minimumAlpha: 0.45,
            popupMenuLayer: 101,
            popupMinimumAlpha: 0.25
        ))

        let statusOwnedPopoverWindows: [[String: Any]] = [
            [numberKey: 20, ownerKey: "SystemMonitor", pidKey: 555, layerKey: 0, alphaKey: 1.0,
             boundsKey: ["X": 1400.0, "Y": 38.0, "Width": 320.0, "Height": 420.0]],
            [numberKey: 21, ownerKey: "Safari", pidKey: 556, layerKey: 0, alphaKey: 1.0,
             boundsKey: ["X": 1400.0, "Y": 38.0, "Width": 320.0, "Height": 420.0]]
        ]
        let detected = MenuBarGeometry.openMenuAndPopoverWindows(
            in: statusOwnedPopoverWindows,
            popupMenuLayer: 101,
            statusLayer: 25,
            floatingLayer: 3,
            menuBarHeight: 38,
            screenWidth: 1920,
            rightAreaMinX: 1064,
            statusItemOwnerPIDs: [555]
        )
        XCTAssertEqual(detected.map(\.ownerName), ["SystemMonitor"])

        let cgScreen = CGRect(x: 0, y: 0, width: 1920, height: 1243)
        XCTAssertTrue(MenuBarGeometry.isPointInTopRightHotCorner(cgPoint: CGPoint(x: 1918, y: 2), screenFrameCG: cgScreen))
        XCTAssertFalse(MenuBarGeometry.isPointInTopRightHotCorner(cgPoint: CGPoint(x: 1850, y: 18), screenFrameCG: cgScreen))

        let slidingNC: [[String: Any]] = [
            [ownerKey: "Notification Center", onscreenKey: true, alphaKey: 0.45,
             boundsKey: ["X": 1700.0, "Y": 38.0, "Width": 220.0, "Height": 900.0]]
        ]
        XCTAssertTrue(MenuBarGeometry.hasVisibleNotificationCenterWindow(in: slidingNC, screenWidth: 1920))

        let toastOnly: [[String: Any]] = [
            [ownerKey: "Notification Center", onscreenKey: true, alphaKey: 1.0,
             boundsKey: ["X": 1540.0, "Y": 48.0, "Width": 340.0, "Height": 100.0]]
        ]
        XCTAssertFalse(MenuBarGeometry.hasVisibleNotificationCenterWindow(in: toastOnly, screenWidth: 1920))
    }

    func testGroupedSpacerPositioningAndCollapsedHitFiltering() {
        let mainFrame = CGRect(x: 1344, y: 1205, width: 24, height: 38)
        let validSpacer = CGRect(x: 1064, y: 1205, width: 280, height: 38)
        let misplacedSpacer = CGRect(x: 1400, y: 1205, width: 280, height: 38)

        XCTAssertTrue(MenuBarGeometry.isSpacerPositionedLeftOfMainItem(spacerFrame: validSpacer, mainFrame: mainFrame))
        XCTAssertFalse(MenuBarGeometry.isSpacerPositionedLeftOfMainItem(spacerFrame: misplacedSpacer, mainFrame: mainFrame))

        let mainCGRect = CGRect(x: 1344, y: 7, width: 24, height: 24)
        XCTAssertTrue(MenuBarGeometry.isPointInCollapsedSpacerArea(cgPoint: CGPoint(x: 1250, y: 19), mainItemRect: mainCGRect, isGroupCollapsed: true))
        XCTAssertFalse(MenuBarGeometry.isPointInCollapsedSpacerArea(cgPoint: CGPoint(x: 1350, y: 19), mainItemRect: mainCGRect, isGroupCollapsed: true))
        XCTAssertFalse(MenuBarGeometry.isPointInCollapsedSpacerArea(cgPoint: CGPoint(x: 1250, y: 19), mainItemRect: mainCGRect, isGroupCollapsed: false))

        XCTAssertTrue(MenuBarGeometry.shouldSuppressOwnMenuOnHover(isGroupCollapsed: true, suppressOwnMenuUntilLeaving: false))
        XCTAssertTrue(MenuBarGeometry.shouldSuppressOwnMenuOnHover(isGroupCollapsed: false, suppressOwnMenuUntilLeaving: true))
        XCTAssertFalse(MenuBarGeometry.shouldSuppressOwnMenuOnHover(isGroupCollapsed: false, suppressOwnMenuUntilLeaving: false))
    }

    func testStatusItemVerticalPaddingAndHorizontalOverlapDisambiguation() {
        let lmStudio = MenuBarStatusItem(rect: CGRect(x: 1450, y: 7, width: 40, height: 24), isAppleItem: false, ownerPID: 10)
        let sparkle = MenuBarStatusItem(rect: CGRect(x: 1488, y: 7, width: 34.5, height: 24), isAppleItem: false, ownerPID: 11)
        let items = [lmStudio, sparkle]

        // Cursor in top padding (y=2) over Sparkle matches Sparkle horizontally when vertical tolerance is enabled
        XCTAssertNil(MenuBarGeometry.statusItem(at: CGPoint(x: 1505, y: 2), in: items))
        XCTAssertEqual(
            MenuBarGeometry.statusItem(at: CGPoint(x: 1505, y: 2), in: items, allowVerticalMenuBarTolerance: true),
            sparkle
        )

        // 2px horizontal overlap [1488..1490] picks nearest midX instead of first array item
        XCTAssertEqual(
            MenuBarGeometry.statusItem(at: CGPoint(x: 1489, y: 19), in: items, allowVerticalMenuBarTolerance: true),
            sparkle
        )
        XCTAssertEqual(
            MenuBarGeometry.statusItem(at: CGPoint(x: 1487, y: 19), in: items, allowVerticalMenuBarTolerance: true),
            lmStudio
        )
    }

    func testBug2ScreenSharingPillVsAntigravityBoundaryAndTightGap() {
        let purplePill = MenuBarStatusItem(rect: CGRect(x: 1318.5, y: 7, width: 49, height: 24), isAppleItem: true, ownerPID: 1108)
        let antigravity = MenuBarStatusItem(rect: CGRect(x: 1374, y: 7, width: 40, height: 24), isAppleItem: false, ownerPID: 33262)
        let items = [purplePill, antigravity]

        // Moving 7pt from Antigravity's left edge (1374) into Purple Pill's right edge (1367) must NOT suppress
        XCTAssertFalse(MenuBarGeometry.shouldSuppressForLastTrigger(
            currentAppKitPoint: CGPoint(x: 1367, y: 1224),
            currentCGPoint: CGPoint(x: 1367, y: 19),
            currentItem: purplePill,
            lastTriggerAppKitPoint: CGPoint(x: 1374, y: 1224),
            lastTriggeredItem: antigravity
        ))

        // Crossing into a different item resets hover timer even within 3pt jitter radius
        XCTAssertTrue(MenuBarGeometry.shouldResetHoverTimer(
            currentPoint: CGPoint(x: 1367, y: 1224),
            pendingHoverLocation: CGPoint(x: 1369, y: 1224),
            currentItem: purplePill,
            pendingItem: antigravity,
            jitterRadius: 3
        ))

        // Tight 6.5pt gap [1367.5 .. 1374] is detected, while open area to left (1200) is not
        XCTAssertTrue(MenuBarGeometry.isPointInTightGapBetweenStatusItems(CGPoint(x: 1371, y: 19), in: items))
        XCTAssertFalse(MenuBarGeometry.isPointInTightGapBetweenStatusItems(CGPoint(x: 1367, y: 19), in: items))
        XCTAssertFalse(MenuBarGeometry.isPointInTightGapBetweenStatusItems(CGPoint(x: 1200, y: 19), in: items))
    }

    func testBug3ClockItemSuppressesRetriggerAcrossFullWidthAndWhenNotificationCenterOpen() {
        let clock = MenuBarStatusItem(rect: CGRect(x: 1772, y: 0, width: 128, height: 38), isAppleItem: true, ownerPID: 1108)
        let battery = MenuBarStatusItem(rect: CGRect(x: 1648, y: 0, width: 26, height: 38), isAppleItem: true, ownerPID: 1108)

        XCTAssertTrue(MenuBarGeometry.isClockStatusItem(clock, screenWidth: 1920))
        XCTAssertFalse(MenuBarGeometry.isClockStatusItem(battery, screenWidth: 1920))

        // Moving 90pt inside the 128pt Clock item remains suppressed
        XCTAssertTrue(MenuBarGeometry.shouldSuppressForLastTrigger(
            currentAppKitPoint: CGPoint(x: 1875, y: 1224),
            currentCGPoint: CGPoint(x: 1875, y: 19),
            currentItem: clock,
            lastTriggerAppKitPoint: CGPoint(x: 1785, y: 1224),
            lastTriggeredItem: clock
        ))

        // Moving out to Battery is immediately allowed
        XCTAssertFalse(MenuBarGeometry.shouldSuppressForLastTrigger(
            currentAppKitPoint: CGPoint(x: 1660, y: 1224),
            currentCGPoint: CGPoint(x: 1660, y: 19),
            currentItem: battery,
            lastTriggerAppKitPoint: CGPoint(x: 1785, y: 1224),
            lastTriggeredItem: clock
        ))

        // When Notification Center is open, hovering Clock skips, while Battery still switches
        let ncOpen = [OpenMenuWindow(
            windowID: 50,
            ownerName: "Notification Center",
            ownerPID: 799,
            layer: 23,
            bounds: CGRect(x: 1520, y: 38, width: 380, height: 900)
        )]
        XCTAssertTrue(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: ncOpen,
            isInRightMenuBar: true,
            isCursorOverAppleRightItem: true,
            isCursorOverClockItem: true
        ))
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: ncOpen,
            isInRightMenuBar: true,
            isCursorOverAppleRightItem: true,
            isCursorOverClockItem: false
        ))

        // Control Center open -> hovering Clock allows click so Control Center dismisses and Clock opens Notification Center
        let controlCenterOpen = [OpenMenuWindow(
            windowID: 51,
            ownerName: "Control Center",
            ownerPID: 1108,
            layer: 25,
            bounds: CGRect(x: 1500, y: 38, width: 320, height: 420)
        )]
        XCTAssertFalse(MenuBarGeometry.shouldSkipClickForOpenMenus(
            openMenus: controlCenterOpen,
            isInRightMenuBar: true,
            isCursorOverAppleRightItem: true,
            isCursorOverClockItem: true
        ))
    }

    func testAppVersionParsingAndChannelSelection() {
        let v102 = AppVersion(rawString: "v1.0.2")!
        let v103 = AppVersion(rawString: "1.0.3")!
        let v104Exp1 = AppVersion(rawString: "v1.0.4-exp.1")!
        let v104Exp2 = AppVersion(rawString: "v1.0.4-exp.2")!
        let v104Exp10 = AppVersion(rawString: "v1.0.4-exp.10")!
        let v104Stable = AppVersion(rawString: "v1.0.4")!

        XCTAssertTrue(v103 > v102)
        XCTAssertTrue(v104Exp1 > v103)
        XCTAssertTrue(v104Exp2 > v104Exp1)
        XCTAssertTrue(v104Exp10 > v104Exp2)
        XCTAssertTrue(v104Stable > v104Exp10)

        let zipAsset = GitHubRelease.Asset(
            name: "DoubleThink.zip",
            browserDownloadURL: URL(string: "https://example.com/DoubleThink.zip")!,
            size: 100
        )
        let dmgAsset = GitHubRelease.Asset(
            name: "DoubleThink.dmg",
            browserDownloadURL: URL(string: "https://example.com/DoubleThink.dmg")!,
            size: 200
        )

        let stable103 = GitHubRelease(
            tagName: "v1.0.3",
            name: "DoubleThink v1.0.3",
            body: nil,
            prerelease: false,
            draft: false,
            htmlURL: nil,
            assets: [dmgAsset, zipAsset]
        )
        let exp104 = GitHubRelease(
            tagName: "v1.0.4-exp.1",
            name: "DoubleThink v1.0.4-exp.1 (Experimental)",
            body: nil,
            prerelease: true,
            draft: false,
            htmlURL: nil,
            assets: [dmgAsset, zipAsset]
        )
        let draft105 = GitHubRelease(
            tagName: "v1.0.5",
            name: "Draft",
            body: nil,
            prerelease: false,
            draft: true,
            htmlURL: nil,
            assets: [zipAsset]
        )

        let releases = [draft105, exp104, stable103]

        // Stable channel skips prereleases and drafts
        XCTAssertNil(UpdateReleaseSelector.selectCandidate(
            from: releases,
            currentVersion: v103,
            developerModeEnabled: false
        ))

        // Developer mode selects experimental prerelease and prefers .zip over .dmg
        let devCandidate = UpdateReleaseSelector.selectCandidate(
            from: releases,
            currentVersion: v103,
            developerModeEnabled: true
        )
        XCTAssertEqual(devCandidate?.version, v104Exp1)
        XCTAssertEqual(devCandidate?.asset.name, "DoubleThink.zip")
        XCTAssertEqual(devCandidate?.isDowngradeToStable, false)

        // Turning Developer Mode OFF while on prerelease allows explicit switch back to Stable
        let downgradeCandidate = UpdateReleaseSelector.selectCandidate(
            from: releases,
            currentVersion: v104Exp1,
            developerModeEnabled: false,
            allowDowngradeToStable: true
        )
        XCTAssertEqual(downgradeCandidate?.version, v103)
        XCTAssertEqual(downgradeCandidate?.isDowngradeToStable, true)
    }

    func testInterfaceModelReflectsControlsAndUpdaterState() {
        let updater = UpdateManager()
        XCTAssertFalse(updater.isChecking)
        XCTAssertFalse(updater.isInstalling)
        XCTAssertNil(updater.availableCandidate)

        let model = DoubleThinkInterfaceModel(
            updateManager: updater,
            isAccessibilityTrusted: false,
            isHoverEnabled: true,
            supportsGrouping: true,
            isGroupCollapsed: true,
            isAutoCollapseEnabled: true,
            isLaunchAtLoginEnabled: false
        )

        XCTAssertFalse(model.isAccessibilityTrusted)
        XCTAssertTrue(model.isHoverEnabled)
        XCTAssertTrue(model.supportsGrouping)
        XCTAssertTrue(model.isGroupCollapsed)
        XCTAssertTrue(model.isAutoCollapseEnabled)
        XCTAssertFalse(model.isLaunchAtLoginEnabled)

        var toggledHover: Bool?
        model.onSetHoverEnabled = { toggledHover = $0 }
        model.onSetHoverEnabled?(false)
        XCTAssertEqual(toggledHover, false)
    }

    func testCollapsedSpacerLengthStaysWithinNotchedMenuBarTrack() {
        let screen = ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1243),
            visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1205.5),
            auxiliaryTopLeftArea: CGRect(x: 0, y: 1205.5, width: 856, height: 37.5),
            auxiliaryTopRightArea: CGRect(x: 1064, y: 1205.5, width: 856, height: 37.5)
        )
        let mainFrame = CGRect(x: 1473, y: 1205, width: 40, height: 38)
        let length = MenuBarGeometry.collapsedSpacerLength(for: screen, mainFrame: mainFrame)

        XCTAssertGreaterThanOrEqual(length, 409)
        XCTAssertLessThan(length, 856)
    }

    func testNotificationCenterIgnoresDesktopWidgetsAndDetectsEmergingControlCenter() {
        let desktopWidget: [String: Any] = [
            kCGWindowOwnerName as String: "Notification Center",
            kCGWindowOwnerPID as String: 799,
            kCGWindowNumber as String: 401,
            kCGWindowLayer as String: -2147483601,
            kCGWindowIsOnscreen as String: true,
            kCGWindowAlpha as String: 1.0,
            kCGWindowBounds as String: CGRect(x: 188, y: 244, width: 360, height: 360).dictionaryRepresentation
        ]

        XCTAssertFalse(
            MenuBarGeometry.hasVisibleNotificationCenterWindow(in: [desktopWidget], screenWidth: 1920)
        )

        let fadingControlCenter: [String: Any] = [
            kCGWindowOwnerName as String: "Control Center",
            kCGWindowOwnerPID as String: 653,
            kCGWindowNumber as String: 402,
            kCGWindowLayer as String: 25,
            kCGWindowIsOnscreen as String: true,
            kCGWindowAlpha as String: 0.35,
            kCGWindowBounds as String: CGRect(x: 1500, y: 42, width: 340, height: 520).dictionaryRepresentation
        ]

        XCTAssertTrue(
            MenuBarGeometry.openMenuAndPopoverWindows(
                in: [desktopWidget, fadingControlCenter],
                popupMenuLayer: 101,
                statusLayer: 25,
                menuBarHeight: 38,
                screenWidth: 1920,
                rightAreaMinX: 1064,
                popoverMinimumAlpha: 0.15
            ).map(\.windowID) == [402]
        )
    }
}
