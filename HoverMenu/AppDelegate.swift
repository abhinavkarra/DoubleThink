import Cocoa
import CoreGraphics
import os
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum Config {
        static let hoverDelay: TimeInterval = 0.06
        static let hoverTimerTolerance: TimeInterval = 0.005
        static let hoverJitterRadius: CGFloat = 6
        static let retriggerDistance: CGFloat = 15
        static let permissionPollInterval: TimeInterval = 1.0
        static let relaunchArg = "--relaunched-after-ax"
    }

    private let logger = Logger(subsystem: "com.doublethink.app", category: "hover")
    private var hoverTimer: Timer?
    private var permissionPollTimer: Timer?
    private var accessibilityObserver: NSObjectProtocol?
    private var mouseMonitor: Any?
    private var pendingHoverLocation: CGPoint?
    private var lastTriggerLocation: CGPoint?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Avoid prompting for Accessibility or registering Login Items when hosted by XCTest.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        registerLaunchAtLoginIfNeeded()
        requestAccessibilityAndStartMonitoring()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelPendingHover()
        stopPermissionObservers()
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
    }

    // MARK: - Launch at Login

    private func registerLaunchAtLoginIfNeeded() {
        let service = SMAppService.mainApp
        guard service.status == .notRegistered else {
            return
        }
        do {
            try service.register()
        } catch {
            logger.error("Unable to register for Launch at Login: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Accessibility & Global Mouse Monitoring

    private func requestAccessibilityAndStartMonitoring() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary

        if AXIsProcessTrustedWithOptions(options) {
            logger.notice("Accessibility trusted at launch; starting global mouse monitor.")
            startMonitoring()
            return
        }

        logger.notice("Waiting for Accessibility permission in System Settings > Privacy & Security > Accessibility.")
        accessibilityObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self?.checkAccessibilityTransition()
            }
        }

        permissionPollTimer = Timer.scheduledTimer(
            withTimeInterval: Config.permissionPollInterval,
            repeats: true
        ) { [weak self] _ in
            self?.checkAccessibilityTransition()
        }
    }

    private func checkAccessibilityTransition() {
        guard AXIsProcessTrusted() else { return }
        stopPermissionObservers()

        // macOS SkyLight/WindowServer caches event-posting permission at process launch,
        // so relaunch cleanly once Accessibility transitions from denied to granted.
        if !CommandLine.arguments.contains(Config.relaunchArg),
           Bundle.main.bundleURL.pathExtension == "app" {
            relaunchApp()
        } else {
            logger.notice("Accessibility granted; starting global mouse monitor.")
            startMonitoring()
        }
    }

    private func stopPermissionObservers() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        if let observer = accessibilityObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            accessibilityObserver = nil
        }
    }

    private func relaunchApp() {
        logger.notice("Accessibility granted; relaunching DoubleThink so HID event posting activates.")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [Config.relaunchArg]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { [weak self] _, error in
            if let error {
                self?.logger.error("Failed to relaunch DoubleThink: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async {
                    self?.startMonitoring()
                }
                return
            }
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
    }

    private func startMonitoring() {
        guard mouseMonitor == nil else { return }

        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            self?.handleMouseMove()
        }
        logger.notice("Global mouse monitor active.")
    }

    // MARK: - Hover Handling

    private func handleMouseMove() {
        guard let target = currentEligibleMenuBarTarget(checkOpenMenu: false) else {
            cancelPendingHover()
            return
        }

        if hoverTimer != nil,
           !MenuBarGeometry.shouldResetHoverTimer(
               currentPoint: target.location,
               pendingHoverLocation: pendingHoverLocation,
               jitterRadius: Config.hoverJitterRadius
           ) {
            return
        }

        cancelPendingHover()
        pendingHoverLocation = target.location

        let timer = Timer(timeInterval: Config.hoverDelay, repeats: false) { [weak self] _ in
            self?.triggerHoverClickIfEligible()
        }
        timer.tolerance = Config.hoverTimerTolerance
        RunLoop.main.add(timer, forMode: .common)
        hoverTimer = timer
    }

    private func cancelPendingHover() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        pendingHoverLocation = nil
    }

    private func triggerHoverClickIfEligible() {
        hoverTimer = nil
        pendingHoverLocation = nil

        guard let target = currentEligibleMenuBarTarget(checkOpenMenu: true) else {
            return
        }

        simulateClick(at: target.location, screens: target.screens)
        lastTriggerLocation = target.location
    }

    private func currentEligibleMenuBarTarget(checkOpenMenu: Bool) -> (location: CGPoint, screens: [ScreenMetrics])? {
        guard NSEvent.pressedMouseButtons == 0 else {
            return nil
        }

        let mouseLoc = NSEvent.mouseLocation
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))

        guard let screen = MenuBarGeometry.screenContaining(point: mouseLoc, screens: screens),
              MenuBarGeometry.isPointInMenuBar(mouseLoc, screen: screen) else {
            lastTriggerLocation = nil
            return nil
        }

        guard !MenuBarGeometry.shouldSuppressRetrigger(
            currentPoint: mouseLoc,
            lastTriggerLocation: lastTriggerLocation,
            minimumDistance: Config.retriggerDistance
        ) else {
            return nil
        }

        if checkOpenMenu, isMenuAlreadyOpen() {
            logger.debug("Skipping hover click: popup menu already open.")
            return nil
        }

        return (mouseLoc, screens)
    }

    private func isMenuAlreadyOpen() -> Bool {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let popupLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return MenuBarGeometry.hasVisiblePopupMenu(in: windowList, popupMenuLayer: popupLayer)
    }

    private func simulateClick(at nsLoc: CGPoint, screens: [ScreenMetrics]) {
        let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens)
            ?? CGDisplayBounds(CGMainDisplayID()).height
        guard primaryHeight > 0 else { return }

        let cgLoc = MenuBarGeometry.cgPoint(fromAppKit: nsLoc, primaryScreenHeight: primaryHeight)

        guard let source = CGEventSource(stateID: .hidSystemState),
              let mouseDown = CGEvent(
                mouseEventSource: source,
                mouseType: .leftMouseDown,
                mouseCursorPosition: cgLoc,
                mouseButton: .left
              ),
              let mouseUp = CGEvent(
                mouseEventSource: source,
                mouseType: .leftMouseUp,
                mouseCursorPosition: cgLoc,
                mouseButton: .left
              ) else {
            logger.error("Failed to construct CGEvent click at (\(cgLoc.x, privacy: .public), \(cgLoc.y, privacy: .public)).")
            return
        }

        mouseDown.setIntegerValueField(.mouseEventClickState, value: 1)
        mouseUp.setIntegerValueField(.mouseEventClickState, value: 1)

        mouseDown.post(tap: .cghidEventTap)
        mouseUp.post(tap: .cghidEventTap)
    }
}
