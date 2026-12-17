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
}

enum MenuBarGeometry {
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
        let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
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
        minimumDistance: CGFloat = 10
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

    /// Checks `CGWindowListCopyWindowInfo` dictionaries for an active, fully visible popup menu window.
    /// Ignores fading-out menus (`alpha < 0.95`) so moving to the next icon after closing a menu isn't blocked.
    static func hasVisiblePopupMenu(in windowInfoList: [[String: Any]], popupMenuLayer: Int) -> Bool {
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String
        let onscreenKey = kCGWindowIsOnscreen as String

        for info in windowInfoList {
            guard let layer = info[layerKey] as? Int, layer == popupMenuLayer else {
                continue
            }

            if let onscreen = info[onscreenKey] as? Bool, !onscreen {
                continue
            }

            if let alpha = info[alphaKey] as? Double, alpha < 0.95 {
                continue
            }

            if let boundsDict = info[boundsKey] as? [String: Any],
               let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) {
                guard rect.width > 1 && rect.height > 1 else {
                    continue
                }
            }

            return true
        }

        return false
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
}
