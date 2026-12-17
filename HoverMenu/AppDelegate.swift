import Cocoa
import CoreGraphics
import os
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum Config {
        static let hoverDelay: TimeInterval = 0.08
        static let hoverTimerTolerance: TimeInterval = 0.002
        static let clickHoldDuration: TimeInterval = 0.008
        static let hoverJitterRadius: CGFloat = 4
        static let retriggerDistance: CGFloat = 10
        static let permissionPollInterval: TimeInterval = 1.0
        static let relaunchArg = "--relaunched-after-ax"
    }

    private let logger = Logger(subsystem: "com.doublethink.app", category: "hover")
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private var nextEventNumber: Int64 = 1

    private var statusItem: NSStatusItem?
    private var toggleHoverMenuItem: NSMenuItem?
    private var isHoverEnabled = true

    private var latencyActivity: NSObjectProtocol?
    private var hoverTimer: Timer?
    private var permissionPollTimer: Timer?
    private var accessibilityObserver: NSObjectProtocol?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var pendingHoverLocation: CGPoint?
    private var lastTriggerLocation: CGPoint?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Avoid prompting for Accessibility or registering Login Items when hosted by XCTest.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        setupStatusItem()
        registerLaunchAtLoginIfNeeded()
        requestAccessibilityAndStartMonitoring()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelPendingHover()
        stopPermissionObservers()
        stopMonitoring()
    }

    // MARK: - Menu Bar Item

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "brain", accessibilityDescription: "DoubleThink")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "DoubleThink"
        }

        let menu = NSMenu()

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let headerItem = NSMenuItem(title: "DoubleThink v\(version)", action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        menu.addItem(.separator())

        let toggleItem = NSMenuItem(title: "Hover Enabled", action: #selector(toggleHoverEnabled), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.state = .on
        menu.addItem(toggleItem)
        toggleHoverMenuItem = toggleItem

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit DoubleThink", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
    }

    @objc private func toggleHoverEnabled() {
        isHoverEnabled.toggle()
        toggleHoverMenuItem?.state = isHoverEnabled ? .on : .off

        if let button = statusItem?.button {
            button.appearsDisabled = !isHoverEnabled
        }

        if isHoverEnabled {
            beginLowLatencyActivityIfNeeded()
        } else {
            cancelPendingHover()
            lastTriggerLocation = nil
            endLowLatencyActivity()
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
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

    // MARK: - Accessibility & Mouse Monitoring

    private func requestAccessibilityAndStartMonitoring() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary

        if AXIsProcessTrustedWithOptions(options) {
            logger.notice("Accessibility trusted at launch; starting mouse monitor.")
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
            logger.notice("Accessibility granted; starting mouse monitor.")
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
        if isHoverEnabled {
            beginLowLatencyActivityIfNeeded()
        }

        if globalMouseMonitor == nil {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                self?.handleMouseMove()
            }
        }

        if localMouseMonitor == nil {
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                self?.handleMouseMove()
                return event
            }
        }

        logger.notice("Mouse monitors active.")
    }

    private func stopMonitoring() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
        endLowLatencyActivity()
    }

    private func beginLowLatencyActivityIfNeeded() {
        guard latencyActivity == nil else { return }
        latencyActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Low-latency menu bar hover detection"
        )
    }

    private func endLowLatencyActivity() {
        if let activity = latencyActivity {
            ProcessInfo.processInfo.endActivity(activity)
            latencyActivity = nil
        }
    }

    // MARK: - Hover Handling

    private func handleMouseMove() {
        guard isHoverEnabled,
              let target = currentEligibleMenuBarTarget(checkWindowState: false) else {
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

        guard isHoverEnabled,
              let target = currentEligibleMenuBarTarget(checkWindowState: true) else {
            return
        }

        simulateClick(at: target.location, screens: target.screens)
        lastTriggerLocation = target.location
    }

    private func currentEligibleMenuBarTarget(checkWindowState: Bool) -> (location: CGPoint, screens: [ScreenMetrics])? {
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

        if checkWindowState {
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            if let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] {
                let popupLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
                if MenuBarGeometry.hasVisiblePopupMenu(in: windowList, popupMenuLayer: popupLayer) {
                    logger.debug("Skipping hover click: popup menu already open.")
                    return nil
                }

                let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens)
                    ?? CGDisplayBounds(CGMainDisplayID()).height
                if primaryHeight > 0 {
                    let cgPoint = MenuBarGeometry.cgPoint(fromAppKit: mouseLoc, primaryScreenHeight: primaryHeight)
                    let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
                    let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
                    if MenuBarGeometry.isPointOverExpandedOverlay(
                        cgPoint: cgPoint,
                        in: windowList,
                        minimumLayer: statusLayer,
                        menuBarHeight: menuBarHeight
                    ) {
                        logger.debug("Skipping hover click: cursor is over an expanded overlay or notch panel.")
                        return nil
                    }
                }
            }
        }

        return (mouseLoc, screens)
    }

    private func simulateClick(at nsLoc: CGPoint, screens: [ScreenMetrics]) {
        let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens)
            ?? CGDisplayBounds(CGMainDisplayID()).height
        guard primaryHeight > 0 else { return }

        let cgLoc = MenuBarGeometry.cgPoint(fromAppKit: nsLoc, primaryScreenHeight: primaryHeight)

        guard let source = eventSource ?? CGEventSource(stateID: .hidSystemState),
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

        let eventNumber = nextEventNumber
        nextEventNumber += 1
        mouseDown.setIntegerValueField(.mouseEventClickState, value: 1)
        mouseDown.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        mouseUp.setIntegerValueField(.mouseEventClickState, value: 1)
        mouseUp.setIntegerValueField(.mouseEventNumber, value: eventNumber)

        mouseDown.post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + Config.clickHoldDuration) {
            mouseUp.post(tap: .cghidEventTap)
        }
    }
}
