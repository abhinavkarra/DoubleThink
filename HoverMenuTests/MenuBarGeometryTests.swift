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
        XCTAssertFalse(MenuBarGeometry.shouldResetHoverTimer(currentPoint: CGPoint(x: 202, y: 963), pendingHoverLocation: pending))
        XCTAssertTrue(MenuBarGeometry.shouldResetHoverTimer(currentPoint: CGPoint(x: 204, y: 960), pendingHoverLocation: pending))
    }

    func testHasVisiblePopupMenuIgnoresFadingAndOffscreenWindows() {
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String
        let onscreenKey = kCGWindowIsOnscreen as String

        let menuBarOnly: [[String: Any]] = [
            [layerKey: 24, alphaKey: 1.0, boundsKey: ["X": 0.0, "Y": 0.0, "Width": 1512.0, "Height": 38.0]],
            [layerKey: 25, alphaKey: 1.0, boundsKey: ["X": 1200.0, "Y": 0.0, "Width": 24.0, "Height": 38.0]]
        ]
        XCTAssertFalse(MenuBarGeometry.hasVisiblePopupMenu(in: menuBarOnly, popupMenuLayer: 101))

        let fadingOrHiddenPopup: [[String: Any]] = [
            [layerKey: 101, alphaKey: 0.65, boundsKey: ["X": 100.0, "Y": 38.0, "Width": 200.0, "Height": 300.0]],
            [layerKey: 101, onscreenKey: false, alphaKey: 1.0, boundsKey: ["X": 100.0, "Y": 38.0, "Width": 200.0, "Height": 300.0]],
            [layerKey: 101, alphaKey: 1.0, boundsKey: ["X": 0.0, "Y": 0.0, "Width": 0.0, "Height": 0.0]]
        ]
        XCTAssertFalse(MenuBarGeometry.hasVisiblePopupMenu(in: fadingOrHiddenPopup, popupMenuLayer: 101))

        let visiblePopup: [[String: Any]] = [
            [layerKey: 101, alphaKey: 1.0, boundsKey: ["X": 100.0, "Y": 38.0, "Width": 220.0, "Height": 320.0]]
        ]
        XCTAssertTrue(MenuBarGeometry.hasVisiblePopupMenu(in: visiblePopup, popupMenuLayer: 101))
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
}
