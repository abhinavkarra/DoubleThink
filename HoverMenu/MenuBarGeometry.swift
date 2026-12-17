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

    /// Prevents repeated clicks until the cursor moves at least `minimumDistance` points away.
    static func shouldSuppressRetrigger(
        currentPoint: CGPoint,
        lastTriggerLocation: CGPoint?,
        minimumDistance: CGFloat = 12
    ) -> Bool {
        guard let lastLoc = lastTriggerLocation else {
            return false
        }
        return isWithinRadius(currentPoint, lastLoc, radius: minimumDistance)
    }

    /// Keeps an active hover timer running across small hand/trackpad jitter,
    /// resetting only when no timer is pending or the cursor moved beyond `jitterRadius`.
    static func shouldResetHoverTimer(
        currentPoint: CGPoint,
        pendingHoverLocation: CGPoint?,
        jitterRadius: CGFloat = 4
    ) -> Bool {
        guard let pendingLoc = pendingHoverLocation else {
            return true
        }
        return !isWithinRadius(currentPoint, pendingLoc, radius: jitterRadius)
    }

    /// Collects visible, on-screen, non-fading (`alpha >= 0.95`) popup menus (`layer == popupMenuLayer`)
    /// and status-bar popovers (`layer >= statusLayer`, taller than the menu bar, anchored near top,
    /// and not centered inside a hardware notch cutout).
    static func openMenuAndPopoverWindows(
        in windowInfoList: [[String: Any]],
        popupMenuLayer: Int,
        statusLayer: Int,
        menuBarHeight: CGFloat,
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

            let isPopupMenu = layer == popupMenuLayer
            let isMenuAnchoredPopover = layer >= statusLayer &&
                                        layer < popupMenuLayer &&
                                        rect.height > menuBarHeight + 4 &&
                                        rect.minY <= menuBarHeight + 24

            guard isPopupMenu || isMenuAnchoredPopover else {
                continue
            }

            // Exclude notch-centered overlays (e.g. notch utility widgets) from open-menu tracking.
            if !isPopupMenu,
               let notchRange = notchGapHorizontalRange,
               notchRange.contains(rect.midX) {
                continue
            }

            let windowID = (info[numberKey] as? UInt32) ?? CGWindowID(info[numberKey] as? Int ?? 0)
            let ownerName = (info[ownerKey] as? String) ?? ""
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
        menuBarHeight: CGFloat
    ) -> Bool {
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String
        let onscreenKey = kCGWindowIsOnscreen as String

        for info in windowInfoList {
            guard let layer = info[layerKey] as? Int, layer >= minimumLayer else {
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

    /// Decides whether to skip clicking when a menu or popover is already open.
    /// - On the left menu bar, native hover-switching handles adjacent items, so always skip.
    /// - On the right menu bar, skip if an Apple menu is open AND the cursor is on an Apple item
    ///   (native hover-switching handles it). Otherwise, allow switching to a different status item.
    static func shouldSkipClickForOpenMenus(
        openMenus: [OpenMenuWindow],
        isInRightMenuBar: Bool,
        isCursorOverAppleRightItem: Bool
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
