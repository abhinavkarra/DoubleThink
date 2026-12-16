import Cocoa
import CoreGraphics

struct ScreenMetrics: Equatable, Sendable {
    let frame: CGRect
    let visibleFrame: CGRect

    init(frame: CGRect, visibleFrame: CGRect) {
        self.frame = frame
        self.visibleFrame = visibleFrame
    }

    init(screen: NSScreen) {
        self.frame = screen.frame
        self.visibleFrame = screen.visibleFrame
    }
}

enum MenuBarGeometry {
    /// Finds the display containing `point` in AppKit global coordinates.
    /// Uses inclusive upper bounds so cursors resting on the top or right screen edge still match.
    static func screenContaining(point: CGPoint, screens: [ScreenMetrics]) -> ScreenMetrics? {
        if let interiorMatch = screens.first(where: { $0.frame.contains(point) }) {
            return interiorMatch
        }
        return screens.first { screen in
            let f = screen.frame
            return point.x >= f.minX && point.x <= f.maxX &&
                   point.y >= f.minY && point.y <= f.maxY
        }
    }

    /// Returns `true` when `point` lies within a visible menu bar strip at the top of `screen`.
    static func isPointInMenuBar(_ point: CGPoint, screen: ScreenMetrics) -> Bool {
        let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
        guard menuBarHeight > 0 else {
            return false
        }

        let menuBarMinY = screen.frame.maxY - menuBarHeight
        return point.x >= screen.frame.minX &&
               point.x <= screen.frame.maxX &&
               point.y >= menuBarMinY &&
               point.y <= screen.frame.maxY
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
        minimumDistance: CGFloat = 15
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
        jitterRadius: CGFloat = 6
    ) -> Bool {
        guard let pendingLoc = pendingHoverLocation else {
            return true
        }
        return !isWithinRadius(currentPoint, pendingLoc, radius: jitterRadius)
    }

    /// Checks `CGWindowListCopyWindowInfo` dictionaries for an active, visible popup menu window.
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

            if let alpha = info[alphaKey] as? Double, alpha <= 0 {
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
}
