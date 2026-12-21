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
    /// When `allowVerticalMenuBarTolerance` is `true`, points within the menu bar's vertical
    /// top/bottom padding of a shorter third-party status item (e.g. 24pt item inside a 38pt bar)
    /// also match horizontally, and overlapping adjacent items break ties by closest `midX`.
    static func statusItem(
        at cgPoint: CGPoint,
        in items: [MenuBarStatusItem],
        allowVerticalMenuBarTolerance: Bool = false
    ) -> MenuBarStatusItem? {
        let exactMatches = items.filter { rectContainsInclusive($0.rect, point: cgPoint) }
        if !exactMatches.isEmpty {
            return exactMatches.min(by: { abs($0.rect.midX - cgPoint.x) < abs($1.rect.midX - cgPoint.x) })
        }

        guard allowVerticalMenuBarTolerance else {
            return nil
        }

        let horizontalMatches = items.filter { item in
            cgPoint.x >= item.rect.minX &&
            cgPoint.x <= item.rect.maxX &&
            abs(cgPoint.y - item.rect.midY) <= max(item.rect.height, 44) * 0.5
        }
        return horizontalMatches.min(by: { abs($0.rect.midX - cgPoint.x) < abs($1.rect.midX - cgPoint.x) })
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

    /// Keeps an active hover timer running while the cursor stays inside the same known status item,
    /// resetting immediately when switching items or moving beyond `jitterRadius` on unmapped regions.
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
        if currentItem != nil {
            return false
        }
        guard let pendingLoc = pendingHoverLocation else {
            return true
        }
        return !isWithinRadius(currentPoint, pendingLoc, radius: jitterRadius)
    }

    /// Collects visible, on-screen popup menus (`layer == popupMenuLayer`), status-bar popovers,
    /// status-item-owned normal-layer popovers, and right-side floating panels / Notification Center drawers.
    static func openMenuAndPopoverWindows(
        in windowInfoList: [[String: Any]],
        popupMenuLayer: Int,
        statusLayer: Int,
        floatingLayer: Int = Int(CGWindowLevelForKey(.floatingWindow)),
        menuBarHeight: CGFloat,
        screenWidth: CGFloat = 0,
        rightAreaMinX: CGFloat? = nil,
        notchGapHorizontalRange: ClosedRange<CGFloat>? = nil,
        statusItemOwnerPIDs: Set<pid_t> = [],
        popoverMinimumAlpha: Double = 0.95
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

            let alpha = (info[alphaKey] as? Double) ?? 1.0
            let ownerName = (info[ownerKey] as? String) ?? ""
            let isNotificationCenter = notificationCenterOwnerNames.contains(ownerName)
            let minimumAlpha = isNotificationCenter ? min(0.5, popoverMinimumAlpha) : popoverMinimumAlpha
            if alpha < minimumAlpha {
                continue
            }

            guard let boundsDict = info[boundsKey] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.width > 1 && rect.height > 1 else {
                continue
            }

            // Exclude drawers that have already slid off the horizontal screen bounds during dismissal.
            if screenWidth > 0 && (rect.minX >= screenWidth - 2 || rect.maxX <= 2) {
                continue
            }

            // Exclude full-screen system backdrops (such as Notification Center's full-display host window).
            if screenWidth > 0 && rect.width >= screenWidth * 0.9 && rect.height > menuBarHeight + 4 {
                continue
            }

            let windowID = (info[numberKey] as? UInt32) ?? CGWindowID(info[numberKey] as? Int ?? 0)
            let ownerPID = pid_t(info[pidKey] as? Int ?? 0)
            let rightThresholdX = rightAreaMinX ?? (screenWidth > 0 ? screenWidth * 0.5 : 0)

            let isPopupMenu = layer == popupMenuLayer
            let isStatusAnchoredPopover = !isNotificationCenter &&
                                          layer >= statusLayer &&
                                          layer <= popupMenuLayer + 5 &&
                                          rect.height > menuBarHeight + 4 &&
                                          rect.minY <= menuBarHeight + 56

            let isRightEdgeAnchoredFloat: Bool
            if !isNotificationCenter &&
               layer >= floatingLayer && layer < statusLayer &&
               rect.height > menuBarHeight + 4 &&
               rect.minY >= menuBarHeight - 8 &&
               rect.minY <= menuBarHeight + 48 &&
               (screenWidth <= 0 || rect.width <= 600) {
                let anchoredRight = rect.midX >= rightThresholdX - 80
                isRightEdgeAnchoredFloat = anchoredRight || appleMenuOwnerNames.contains(ownerName)
            } else {
                isRightEdgeAnchoredFloat = false
            }

            let isStatusOwnedPopoverWindow = !isNotificationCenter &&
                                             layer >= 0 && layer < floatingLayer &&
                                             statusItemOwnerPIDs.contains(ownerPID) &&
                                             rect.height > menuBarHeight + 4 &&
                                             rect.height <= 900 &&
                                             rect.minY >= menuBarHeight - 8 &&
                                             rect.minY <= menuBarHeight + 48 &&
                                             (screenWidth <= 0 || rect.width <= 600) &&
                                             rect.midX >= rightThresholdX - 80

            let isNotificationCenterRightAnchored = screenWidth <= 0 ||
                                                    rect.maxX >= screenWidth - 80 ||
                                                    rect.minX >= screenWidth * 0.5
            let isNotificationCenterDrawer = isNotificationCenter &&
                                             layer >= 0 &&
                                             isNotificationCenterRightAnchored &&
                                             rect.height >= 200 &&
                                             rect.width >= 150

            guard isPopupMenu || isStatusAnchoredPopover || isRightEdgeAnchoredFloat || isStatusOwnedPopoverWindow || isNotificationCenterDrawer else {
                continue
            }

            // Exclude notch-centered overlays (e.g. notch utility widgets) from open-menu tracking.
            if !isPopupMenu,
               let notchRange = notchGapHorizontalRange,
               notchRange.contains(rect.midX) {
                continue
            }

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
        screenWidth: CGFloat = 0,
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

            if screenWidth > 0 && rect.width >= screenWidth * 0.9 {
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
        item.isAppleItem && item.rect.width >= 55 && item.rect.maxX >= screenWidth - 40
    }

    /// Spatial fallback when macOS Accessibility does not expose individual Clock bounds.
    static func isPointInClockRegion(
        cgPoint: CGPoint,
        screenFrameCG: CGRect,
        clockRegionWidth: CGFloat = 150
    ) -> Bool {
        cgPoint.x >= screenFrameCG.maxX - clockRegionWidth &&
        cgPoint.x <= screenFrameCG.maxX &&
        cgPoint.y >= screenFrameCG.minY
    }

    /// Decides whether to skip clicking when a menu or popover is already open.
    /// - On the left menu bar, skip only if a left-side menu is open (native hover-switching handles adjacent items),
    ///   so right-side popovers/menus never block left-side app menus.
    /// - On the right menu bar:
    ///   - Skip when Notification Center is open and the cursor is on the Clock (prevents toggle-closing).
    ///   - Otherwise allow clicking so active menus/Control Center popovers dismiss and switch cleanly.
    static func shouldSkipClickForOpenMenus(
        openMenus: [OpenMenuWindow],
        isInRightMenuBar: Bool,
        isCursorOverAppleRightItem: Bool,
        isCursorOverClockItem: Bool = false,
        rightAreaMinX: CGFloat? = nil,
        screenWidth: CGFloat = 0
    ) -> Bool {
        guard !openMenus.isEmpty else {
            return false
        }

        if !isInRightMenuBar {
            let leftBoundaryX = rightAreaMinX ?? (screenWidth > 0 ? screenWidth * 0.5 : .greatestFiniteMagnitude)
            return openMenus.contains { menu in
                !notificationCenterOwnerNames.contains(menu.ownerName) && menu.bounds.midX < leftBoundaryX
            }
        }

        let hasOpenNotificationCenter = openMenus.contains { notificationCenterOwnerNames.contains($0.ownerName) }
        if hasOpenNotificationCenter && isCursorOverClockItem {
            return true
        }

        return false
    }

    /// Returns `true` when any previously open menu/popover window is still visible or mid-fade,
    /// avoiding follow-up clicks landing while macOS teardown still intercepts input or while NSMenu fades overlap.
    static func isAnyWindowVisibleOrFading(
        windowIDs: Set<CGWindowID>,
        in windowInfoList: [[String: Any]],
        minimumAlpha: Double = 0.2,
        popupMenuLayer: Int? = nil,
        popupMinimumAlpha: Double = 0.25
    ) -> Bool {
        guard !windowIDs.isEmpty else {
            return false
        }

        let numberKey = kCGWindowNumber as String
        let layerKey = kCGWindowLayer as String
        let onscreenKey = kCGWindowIsOnscreen as String
        let alphaKey = kCGWindowAlpha as String

        for info in windowInfoList {
            let windowID = (info[numberKey] as? UInt32) ?? CGWindowID(info[numberKey] as? Int ?? 0)
            guard windowIDs.contains(windowID) else {
                continue
            }
            if let onscreen = info[onscreenKey] as? Bool, !onscreen {
                continue
            }
            let layer = info[layerKey] as? Int
            let requiredAlpha = (popupMenuLayer != nil && layer == popupMenuLayer) ? popupMinimumAlpha : minimumAlpha
            if let alpha = info[alphaKey] as? Double, alpha < requiredAlpha {
                continue
            }
            return true
        }

        return false
    }

    /// Returns `true` when Notification Center's drawer is visible or sliding in on screen,
    /// preventing post-click verification from toggling it shut mid-animation.
    static func hasVisibleNotificationCenterWindow(
        in windowInfoList: [[String: Any]],
        screenWidth: CGFloat = 0,
        minimumAlpha: Double = 0.25
    ) -> Bool {
        let layerKey = kCGWindowLayer as String
        let ownerKey = kCGWindowOwnerName as String
        let onscreenKey = kCGWindowIsOnscreen as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String

        for info in windowInfoList {
            guard let ownerName = info[ownerKey] as? String,
                  notificationCenterOwnerNames.contains(ownerName) else {
                continue
            }
            if let layer = info[layerKey] as? Int, layer < 0 {
                continue
            }
            if let onscreen = info[onscreenKey] as? Bool, !onscreen {
                continue
            }
            if let alpha = info[alphaKey] as? Double, alpha < minimumAlpha {
                continue
            }
            guard let boundsDict = info[boundsKey] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.height >= 200,
                  rect.width >= 150 else {
                continue
            }
            if screenWidth > 0 && rect.width >= screenWidth * 0.9 {
                continue
            }
            if screenWidth > 0 && (rect.minX >= screenWidth - 2 || rect.maxX <= 2) {
                continue
            }
            if screenWidth > 0 && rect.maxX < screenWidth - 80 && rect.minX < screenWidth * 0.5 {
                continue
            }
            return true
        }
        return false
    }

    /// Excludes the outermost top-right screen corner pixels so Clock hovers don't race Top-Right Hot Corners.
    static func isPointInTopRightHotCorner(
        cgPoint: CGPoint,
        screenFrameCG: CGRect,
        cornerSize: CGFloat = 6
    ) -> Bool {
        cgPoint.x >= screenFrameCG.maxX - cornerSize &&
        cgPoint.y <= screenFrameCG.minY + cornerSize
    }

    /// Computes a spacer length that fits strictly within the right menu bar track so WindowServer
    /// pushes all status items left of the spacer offscreen/behind the notch rather than discarding the spacer itself.
    static func collapsedSpacerLength(
        for screen: ScreenMetrics,
        mainFrame: CGRect,
        expandedLength: CGFloat = 14
    ) -> CGFloat {
        if let rightArea = screen.auxiliaryTopRightArea, !rightArea.isEmpty {
            let maxAllowed = max(240, floor(rightArea.width - 24))
            let distanceToNotch = max(0, mainFrame.minX - rightArea.minX)
            let desired = ceil(distanceToNotch + 28)
            return min(maxAllowed, max(max(expandedLength + 200, 280), desired))
        }

        let maxAllowed = max(320, floor(screen.frame.width * 0.65))
        let distanceToLeft = max(0, mainFrame.minX - screen.frame.minX)
        let desired = ceil(distanceToLeft + 28)
        return min(maxAllowed, max(320, desired))
    }

    /// Verifies that the hidden collapse spacer sits immediately to the left of DoubleThink's main icon.
    static func isSpacerPositionedLeftOfMainItem(spacerFrame: CGRect, mainFrame: CGRect) -> Bool {
        spacerFrame.maxX <= mainFrame.minX + 2
    }

    /// Returns `true` when `cgPoint` lies to the left of DoubleThink's main icon while grouped items are collapsed.
    static func isPointInCollapsedSpacerArea(
        cgPoint: CGPoint,
        mainItemRect: CGRect,
        isGroupCollapsed: Bool
    ) -> Bool {
        isGroupCollapsed && cgPoint.x < mainItemRect.minX
    }

    /// Determines whether hovering DoubleThink's own brain icon should skip opening its settings menu
    /// (for instance, right after expanding grouped items inline via hover).
    static func shouldSuppressOwnMenuOnHover(
        isGroupCollapsed: Bool,
        suppressOwnMenuUntilLeaving: Bool
    ) -> Bool {
        isGroupCollapsed || suppressOwnMenuUntilLeaving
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
