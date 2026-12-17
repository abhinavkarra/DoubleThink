import Cocoa
import CoreGraphics

struct ScreenMetrics: Equatable, Sendable {
    let frame: CGRect
    let visibleFrame: CGRect
    let auxiliaryTopLeftArea: CGRect?
    let auxiliaryTopRightArea: CGRect?

    init(
        frame: CGRect,
        visibleFrame: CGRect,
        auxiliaryTopLeftArea: CGRect? = nil,
        auxiliaryTopRightArea: CGRect? = nil
    ) {
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.auxiliaryTopLeftArea = auxiliaryTopLeftArea
        self.auxiliaryTopRightArea = auxiliaryTopRightArea
    }

    init(screen: NSScreen) {
        self.frame = screen.frame
        self.visibleFrame = screen.visibleFrame
        self.auxiliaryTopLeftArea = screen.auxiliaryTopLeftArea
        self.auxiliaryTopRightArea = screen.auxiliaryTopRightArea
    }

    var menuBarHeight: CGFloat {
        max(0, frame.maxY - visibleFrame.maxY)
    }

    var notchGapHorizontalRange: ClosedRange<CGFloat>? {
        guard let left = auxiliaryTopLeftArea,
              let right = auxiliaryTopRightArea,
              !left.isEmpty,
              !right.isEmpty,
              left.maxX < right.minX else {
            return nil
        }
        return left.maxX...right.minX
    }
}

struct MenuBarStatusItem: Equatable, Sendable {
    let rect: CGRect
    let isAppleItem: Bool
    let ownerPID: pid_t
}

struct OpenMenuWindow: Equatable, Sendable {
    let windowID: CGWindowID
    let ownerName: String
    let ownerPID: pid_t
    let layer: Int
    let bounds: CGRect
}

enum FollowUpDecision: Equatable, Sendable {
    case openNow
    case waitForPreviousMenuToClose
    case abort
}

enum MenuBarGeometry {
    static let appleMenuOwnerNames: Set<String> = [
        "Control Center",
        "SystemUIServer",
        "Window Server",
        "MenuBarAgent"
    ]

    static let notificationCenterOwnerNames: Set<String> = [
        "Notification Center",
        "NotificationCenter"
    ]

    /// Checks inclusive rectangle containment so points resting on the top or right screen edge still match.
    static func rectContainsInclusive(_ rect: CGRect, point: CGPoint) -> Bool {
        point.x >= rect.minX &&
        point.x <= rect.maxX &&
        point.y >= rect.minY &&
        point.y <= rect.maxY
    }

    /// Finds the display containing `point` in AppKit global coordinates.
    static func screenContaining(point: CGPoint, screens: [ScreenMetrics]) -> ScreenMetrics? {
        if let interiorMatch = screens.first(where: { $0.frame.contains(point) }) {
            return interiorMatch
        }
        return screens.first { rectContainsInclusive($0.frame, point: point) }
    }

    /// Returns `true` when `point` lies within a visible menu bar strip at the top of `screen`,
    /// automatically excluding the center hardware notch area on notched displays.
    static func isPointInMenuBar(_ point: CGPoint, screen: ScreenMetrics) -> Bool {
        let menuBarHeight = screen.menuBarHeight
        guard menuBarHeight > 0 else {
            return false
        }

        if let leftArea = screen.auxiliaryTopLeftArea,
           let rightArea = screen.auxiliaryTopRightArea,
           !leftArea.isEmpty,
           !rightArea.isEmpty {
            return rectContainsInclusive(leftArea, point: point) ||
                   rectContainsInclusive(rightArea, point: point)
        }

        let menuBarMinY = screen.frame.maxY - menuBarHeight
        let menuBarRect = CGRect(
            x: screen.frame.minX,
            y: menuBarMinY,
            width: screen.frame.width,
            height: menuBarHeight
        )
        return rectContainsInclusive(menuBarRect, point: point)
    }

    /// Returns `true` when `point` lies in the right-hand menu bar area (status items).
    static func isPointInRightMenuBar(_ point: CGPoint, screen: ScreenMetrics) -> Bool {
        guard let rightArea = screen.auxiliaryTopRightArea, !rightArea.isEmpty else {
            return isPointInMenuBar(point, screen: screen) && point.x >= screen.frame.midX
        }
        return rectContainsInclusive(rightArea, point: point)
    }

    /// Determines the primary display height used to convert between AppKit and CoreGraphics Y coordinates.
    static func primaryScreenHeight(from screens: [ScreenMetrics]) -> CGFloat? {
        if let zeroOrigin = screens.first(where: { $0.frame.origin == .zero }) {
            return zeroOrigin.frame.height
        }
        return screens.first?.frame.height
    }

    /// Converts an AppKit global coordinate (bottom-left primary origin, +Y up)
    /// into a CoreGraphics global coordinate (top-left primary origin, +Y down).
    static func cgPoint(fromAppKit point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    /// Returns `true` when `a` and `b` are strictly closer than `radius` points.
    static func isWithinRadius(_ a: CGPoint, _ b: CGPoint, radius: CGFloat) -> Bool {
        hypot(a.x - b.x, a.y - b.y) < radius
    }

    /// Finds the status bar item containing `cgPoint`, if one is known.
    static func statusItem(at cgPoint: CGPoint, in items: [MenuBarStatusItem]) -> MenuBarStatusItem? {
        items.first { rectContainsInclusive($0.rect, point: cgPoint) }
    }

    /// Returns `true` when `cgPoint` sits inside a tight inter-icon gap (at most `maxGapWidth` wide)
    /// directly between two known status items, avoiding ambiguous clicks near item borders.
    static func isPointInTightGapBetweenStatusItems(
        _ cgPoint: CGPoint,
        in items: [MenuBarStatusItem],
        maxGapWidth: CGFloat = 12
    ) -> Bool {
        guard statusItem(at: cgPoint, in: items) == nil else {
            return false
        }

        let leftNeighbor = items
            .filter { $0.rect.maxX <= cgPoint.x }
            .max(by: { $0.rect.maxX < $1.rect.maxX })
        let rightNeighbor = items
            .filter { $0.rect.minX >= cgPoint.x }
            .min(by: { $0.rect.minX < $1.rect.minX })

        guard let left = leftNeighbor, let right = rightNeighbor else {
            return false
        }

        let gapWidth = right.rect.minX - left.rect.maxX
        return gapWidth > 0 && gapWidth <= maxGapWidth
    }

    /// Prevents repeated clicks until the cursor moves at least `minimumDistance` points away.
    static func shouldSuppressRetrigger(
        currentPoint: CGPoint,
        lastTriggerLocation: CGPoint?,
        minimumDistance: CGFloat = 10
    ) -> Bool {
        guard let lastLoc = lastTriggerLocation else {
            return false
        }
        return isWithinRadius(currentPoint, lastLoc, radius: minimumDistance)
    }

    /// Prevents repeated clicks on the same item while allowing immediate triggers when moving
    /// across item boundaries—even if the adjacent icon is closer than `fallbackRadius`.
    static func shouldSuppressForLastTrigger(
        currentAppKitPoint: CGPoint,
        currentCGPoint: CGPoint,
        currentItem: MenuBarStatusItem?,
        lastTriggerAppKitPoint: CGPoint?,
        lastTriggeredItem: MenuBarStatusItem?,
        fallbackRadius: CGFloat = 10
    ) -> Bool {
        if let lastItem = lastTriggeredItem {
            if let currentItem {
                return currentItem == lastItem
            }
            return rectContainsInclusive(lastItem.rect, point: currentCGPoint)
        }

        if currentItem != nil {
            return false
        }

        return shouldSuppressRetrigger(
            currentPoint: currentAppKitPoint,
            lastTriggerLocation: lastTriggerAppKitPoint,
            minimumDistance: fallbackRadius
        )
    }

    /// Keeps an active hover timer running across small hand/trackpad jitter,
    /// resetting immediately if the cursor moves into a different status item or beyond `jitterRadius`.
    static func shouldResetHoverTimer(
        currentPoint: CGPoint,
        pendingHoverLocation: CGPoint?,
        currentItem: MenuBarStatusItem? = nil,
        pendingItem: MenuBarStatusItem? = nil,
        jitterRadius: CGFloat = 3
    ) -> Bool {
        if currentItem != pendingItem {
            return true
        }
        guard let pendingLoc = pendingHoverLocation else {
            return true
        }
        return !isWithinRadius(currentPoint, pendingLoc, radius: jitterRadius)
    }

    /// Collects visible, on-screen, non-fading (`alpha >= 0.95`) popup menus (`layer == popupMenuLayer`),
    /// status-bar popovers, and non-fullscreen right-side floating panels (like Focus, Control Center,
    /// SwiftUI MenuBarExtra popovers, and Notification Center drawers).
    static func openMenuAndPopoverWindows(
        in windowInfoList: [[String: Any]],
        popupMenuLayer: Int,
        statusLayer: Int,
        floatingLayer: Int = Int(CGWindowLevelForKey(.floatingWindow)),
        menuBarHeight: CGFloat,
        screenWidth: CGFloat = 0,
        rightAreaMinX: CGFloat? = nil,
        notchGapHorizontalRange: ClosedRange<CGFloat>? = nil
    ) -> [OpenMenuWindow] {
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String
        let onscreenKey = kCGWindowIsOnscreen as String
        let ownerKey = kCGWindowOwnerName as String
        let pidKey = kCGWindowOwnerPID as String
        let numberKey = kCGWindowNumber as String

        var result: [OpenMenuWindow] = []

        for info in windowInfoList {
            guard let layer = info[layerKey] as? Int else { continue }

            if let onscreen = info[onscreenKey] as? Bool, !onscreen {
                continue
            }

            if let alpha = info[alphaKey] as? Double, alpha < 0.95 {
                continue
            }

            guard let boundsDict = info[boundsKey] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.width > 1 && rect.height > 1 else {
                continue
            }

            // Exclude full-screen system backdrops (such as Notification Center's full-display host window).
            if screenWidth > 0 && rect.width >= screenWidth * 0.9 && rect.height > menuBarHeight + 4 {
                continue
            }

            let ownerName = (info[ownerKey] as? String) ?? ""
            let isPopupMenu = layer == popupMenuLayer
            let isStatusAnchoredPopover = layer >= statusLayer &&
                                          layer <= popupMenuLayer + 5 &&
                                          rect.height > menuBarHeight + 4 &&
                                          rect.minY <= menuBarHeight + 40

            let isRightEdgeAnchoredFloat: Bool
            if layer >= floatingLayer && layer < statusLayer &&
               rect.height > menuBarHeight + 4 &&
               rect.minY >= menuBarHeight - 8 &&
               rect.minY <= menuBarHeight + 40 {
                let anchoredRight = rightAreaMinX.map { rect.maxX >= $0 } ?? true
                isRightEdgeAnchoredFloat = anchoredRight || appleMenuOwnerNames.contains(ownerName)
            } else {
                isRightEdgeAnchoredFloat = false
            }

            let isNotificationCenterDrawer = notificationCenterOwnerNames.contains(ownerName) &&
                                             rect.height > menuBarHeight + 4

            guard isPopupMenu || isStatusAnchoredPopover || isRightEdgeAnchoredFloat || isNotificationCenterDrawer else {
                continue
            }

            // Exclude notch-centered overlays (e.g. notch utility widgets) from open-menu tracking.
            if !isPopupMenu,
               let notchRange = notchGapHorizontalRange,
               notchRange.contains(rect.midX) {
                continue
            }

            let windowID = (info[numberKey] as? UInt32) ?? CGWindowID(info[numberKey] as? Int ?? 0)
            let ownerPID = pid_t(info[pidKey] as? Int ?? 0)

            result.append(OpenMenuWindow(
                windowID: windowID,
                ownerName: ownerName,
                ownerPID: ownerPID,
                layer: layer,
                bounds: rect
            ))
        }

        return result
    }

    /// Returns `true` when `cgPoint` lies inside an expanded overlay/notch window or open popover
    /// taller than the menu bar strip itself, avoiding synthetic clicks into expanded notch apps.
    static func isPointOverExpandedOverlay(
        cgPoint: CGPoint,
        in windowInfoList: [[String: Any]],
        minimumLayer: Int,
        menuBarHeight: CGFloat,
        ignoringWindowIDs: Set<CGWindowID> = []
    ) -> Bool {
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String
        let onscreenKey = kCGWindowIsOnscreen as String
        let numberKey = kCGWindowNumber as String

        for info in windowInfoList {
            guard let layer = info[layerKey] as? Int, layer >= minimumLayer else {
                continue
            }

            let windowID = (info[numberKey] as? UInt32) ?? CGWindowID(info[numberKey] as? Int ?? 0)
            if ignoringWindowIDs.contains(windowID) {
                continue
            }

            if let onscreen = info[onscreenKey] as? Bool, !onscreen {
                continue
            }

            if let alpha = info[alphaKey] as? Double, alpha <= 0.1 {
                continue
            }

            guard let boundsDict = info[boundsKey] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.height > menuBarHeight + 4 else {
                continue
            }

            if rect.contains(cgPoint) {
                return true
            }
        }

        return false
    }

    /// Returns `true` when `item` represents the wide right-edge macOS Clock button (toggles Notification Center).
    static func isClockStatusItem(_ item: MenuBarStatusItem, screenWidth: CGFloat) -> Bool {
        item.isAppleItem && item.rect.width >= 60 && item.rect.maxX >= screenWidth - 40
    }

    /// Decides whether to skip clicking when a menu or popover is already open.
    /// - On the left menu bar, native hover-switching handles adjacent items, so always skip.
    /// - On the right menu bar:
    ///   - Skip when an Apple menu is open and the cursor is on an Apple item (native hover-switching).
    ///   - Skip when Notification Center is open and the cursor is on the Clock (prevents toggle-closing).
    ///   - Otherwise allow switching to the new status item.
    static func shouldSkipClickForOpenMenus(
        openMenus: [OpenMenuWindow],
        isInRightMenuBar: Bool,
        isCursorOverAppleRightItem: Bool,
        isCursorOverClockItem: Bool = false
    ) -> Bool {
        guard !openMenus.isEmpty else {
            return false
        }

        guard isInRightMenuBar else {
            return true
        }

        let hasOpenAppleMenu = openMenus.contains { appleMenuOwnerNames.contains($0.ownerName) }
        if hasOpenAppleMenu && isCursorOverAppleRightItem {
            return true
        }

        let hasOpenNotificationCenter = openMenus.contains { notificationCenterOwnerNames.contains($0.ownerName) }
        if hasOpenNotificationCenter && isCursorOverClockItem {
            return true
        }

        return false
    }

    /// Determines how a post-dismiss switch check should proceed once a click was sent while a menu was open.
    static func followUpDecision(
        openMenus: [OpenMenuWindow],
        previousWindowIDs: Set<CGWindowID>,
        remainingWaitAttempts: Int
    ) -> FollowUpDecision {
        let hasNewWindow = openMenus.contains { !previousWindowIDs.contains($0.windowID) }
        if hasNewWindow {
            return .abort
        }

        if openMenus.isEmpty {
            return .openNow
        }

        return remainingWaitAttempts > 0 ? .waitForPreviousMenuToClose : .abort
    }
}
