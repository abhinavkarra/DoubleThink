import ApplicationServices
import Cocoa
import CoreGraphics
import os
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum Config {
        static let hoverDelay: TimeInterval = 0.075
        static let hoverTimerTolerance: TimeInterval = 0.002
        static let clickHoldDuration: TimeInterval = 0.008
        static let switchFollowUpDelay: TimeInterval = 0.07
        static let hoverJitterRadius: CGFloat = 4
        static let retriggerDistance: CGFloat = 12
        static let permissionPollInterval: TimeInterval = 1.0
        static let appleStatusRectCacheTTL: TimeInterval = 2.0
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
    private var followUpTimer: Timer?
    private var permissionPollTimer: Timer?
    private var accessibilityObserver: NSObjectProtocol?
    private var accessibilityCheckWorkItem: DispatchWorkItem?
    private var hasHandledAccessibilityTransition = false

    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var pendingHoverLocation: CGPoint?
    private var lastTriggerLocation: CGPoint?

    private var cachedAppleStatusRects: [CGRect] = []
    private var cachedAppleStatusRectsTimestamp: TimeInterval = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Avoid prompting for Accessibility or registering Login Items when hosted by XCTest.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        terminateDuplicateInstances()
        setupStatusItem()
        registerLaunchAtLoginIfNeeded()
        requestAccessibilityAndStartMonitoring()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelPendingHover()
        cancelFollowUpClick()
        stopPermissionObservers()
        stopMonitoring()
    }

    // MARK: - Single Instance

    private func terminateDuplicateInstances() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) where app.processIdentifier != currentPID {
            logger.notice("Terminating duplicate DoubleThink instance (pid=\(app.processIdentifier, privacy: .public)).")
            app.terminate()
        }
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

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.2"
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
            cancelFollowUpClick()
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
            guard let self, !self.hasHandledAccessibilityTransition else { return }
            self.accessibilityCheckWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                self?.checkAccessibilityTransition()
            }
            self.accessibilityCheckWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
        }

        permissionPollTimer = Timer.scheduledTimer(
            withTimeInterval: Config.permissionPollInterval,
            repeats: true
        ) { [weak self] _ in
            self?.checkAccessibilityTransition()
        }
    }

    private func checkAccessibilityTransition() {
        guard !hasHandledAccessibilityTransition, AXIsProcessTrusted() else { return }
        hasHandledAccessibilityTransition = true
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
        accessibilityCheckWorkItem?.cancel()
        accessibilityCheckWorkItem = nil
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
              let evaluation = evaluateMenuBarTarget(checkWindowState: false) else {
            cancelPendingHover()
            cancelFollowUpClick()
            return
        }

        if let activeTimer = hoverTimer, activeTimer.isValid,
           !MenuBarGeometry.shouldResetHoverTimer(
               currentPoint: evaluation.location,
               pendingHoverLocation: pendingHoverLocation,
               jitterRadius: Config.hoverJitterRadius
           ) {
            return
        }

        cancelPendingHover()
        cancelFollowUpClick()
        pendingHoverLocation = evaluation.location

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

    private func cancelFollowUpClick() {
        followUpTimer?.invalidate()
        followUpTimer = nil
    }

    private func triggerHoverClickIfEligible() {
        hoverTimer = nil
        pendingHoverLocation = nil

        guard isHoverEnabled,
              let evaluation = evaluateMenuBarTarget(checkWindowState: true) else {
            return
        }

        simulateClick(at: evaluation.location, screens: evaluation.screens)
        lastTriggerLocation = evaluation.location

        // If a modal NSMenu was open and this click only dismissed it without opening the new item yet,
        // check shortly after and post one opening click if cursor stayed on the new icon.
        if !evaluation.openMenuWindowIDs.isEmpty {
            scheduleFollowUpOpenCheck(at: evaluation.location, previousWindowIDs: evaluation.openMenuWindowIDs)
        }
    }

    private func scheduleFollowUpOpenCheck(at originLocation: CGPoint, previousWindowIDs: Set<CGWindowID>) {
        cancelFollowUpClick()
        let timer = Timer(timeInterval: Config.switchFollowUpDelay, repeats: false) { [weak self] _ in
            self?.performFollowUpOpenIfNeeded(originLocation: originLocation, previousWindowIDs: previousWindowIDs)
        }
        timer.tolerance = Config.hoverTimerTolerance
        RunLoop.main.add(timer, forMode: .common)
        followUpTimer = timer
    }

    private func performFollowUpOpenIfNeeded(originLocation: CGPoint, previousWindowIDs: Set<CGWindowID>) {
        followUpTimer = nil

        guard isHoverEnabled,
              NSEvent.pressedMouseButtons == 0 else {
            return
        }

        let currentLoc = NSEvent.mouseLocation
        guard MenuBarGeometry.isWithinRadius(currentLoc, originLocation, radius: Config.hoverJitterRadius) else {
            return
        }

        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        guard let screen = MenuBarGeometry.screenContaining(point: currentLoc, screens: screens),
              MenuBarGeometry.isPointInMenuBar(currentLoc, screen: screen) else {
            return
        }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return
        }

        let openMenus = MenuBarGeometry.openMenuAndPopoverWindows(
            in: windowList,
            popupMenuLayer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
            statusLayer: Int(CGWindowLevelForKey(.statusWindow)),
            menuBarHeight: screen.menuBarHeight,
            notchGapHorizontalRange: screen.notchGapHorizontalRange
        )

        // If either a popup menu is currently open or a brand-new window opened, do not click again.
        let hasNewWindow = openMenus.contains { !previousWindowIDs.contains($0.windowID) }
        guard openMenus.isEmpty && !hasNewWindow else {
            return
        }

        simulateClick(at: currentLoc, screens: screens)
        lastTriggerLocation = currentLoc
    }

    private struct MenuBarEvaluation {
        let location: CGPoint
        let screens: [ScreenMetrics]
        let openMenuWindowIDs: Set<CGWindowID>
    }

    private func evaluateMenuBarTarget(checkWindowState: Bool) -> MenuBarEvaluation? {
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

        guard checkWindowState else {
            return MenuBarEvaluation(location: mouseLoc, screens: screens, openMenuWindowIDs: [])
        }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return MenuBarEvaluation(location: mouseLoc, screens: screens, openMenuWindowIDs: [])
        }

        let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens)
            ?? CGDisplayBounds(CGMainDisplayID()).height
        let cgPoint = MenuBarGeometry.cgPoint(fromAppKit: mouseLoc, primaryScreenHeight: primaryHeight)
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

        if primaryHeight > 0,
           MenuBarGeometry.isPointOverExpandedOverlay(
               cgPoint: cgPoint,
               in: windowList,
               minimumLayer: statusLayer,
               menuBarHeight: screen.menuBarHeight
           ) {
            logger.debug("Skipping hover click: cursor is over an expanded overlay or notch panel.")
            return nil
        }

        let openMenus = MenuBarGeometry.openMenuAndPopoverWindows(
            in: windowList,
            popupMenuLayer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
            statusLayer: statusLayer,
            menuBarHeight: screen.menuBarHeight,
            notchGapHorizontalRange: screen.notchGapHorizontalRange
        )

        if !openMenus.isEmpty {
            let isInRight = MenuBarGeometry.isPointInRightMenuBar(mouseLoc, screen: screen)
            let isOverAppleRight = isInRight && primaryHeight > 0 && isCGPointOverAppleRightStatusItem(cgPoint)
            if MenuBarGeometry.shouldSkipClickForOpenMenus(
                openMenus: openMenus,
                isInRightMenuBar: isInRight,
                isCursorOverAppleRightItem: isOverAppleRight
            ) {
                logger.debug("Skipping hover click: native hover-switching active.")
                return nil
            }
        }

        return MenuBarEvaluation(
            location: mouseLoc,
            screens: screens,
            openMenuWindowIDs: Set(openMenus.map(\.windowID))
        )
    }

    private func isCGPointOverAppleRightStatusItem(_ cgPoint: CGPoint) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if now - cachedAppleStatusRectsTimestamp > Config.appleStatusRectCacheTTL {
            cachedAppleStatusRects = queryAppleRightStatusRects()
            cachedAppleStatusRectsTimestamp = now
        }
        return cachedAppleStatusRects.contains { MenuBarGeometry.rectContainsInclusive($0, point: cgPoint) }
    }

    private func queryAppleRightStatusRects() -> [CGRect] {
        guard let agentPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
            .first?.processIdentifier else {
            return []
        }

        let agentAX = AXUIElementCreateApplication(agentPID)
        var extrasBar: AnyObject?
        guard AXUIElementCopyAttributeValue(agentAX, kAXExtrasMenuBarAttribute as CFString, &extrasBar) == .success,
              let barElement = extrasBar else {
            return []
        }

        var children: AnyObject?
        guard AXUIElementCopyAttributeValue(barElement as! AXUIElement, kAXChildrenAttribute as CFString, &children) == .success,
              let items = children as? [AXUIElement] else {
            return []
        }

        var rects: [CGRect] = []
        for item in items {
            var posValue: AnyObject?
            var sizeValue: AnyObject?
            guard AXUIElementCopyAttributeValue(item, kAXPositionAttribute as CFString, &posValue) == .success,
                  AXUIElementCopyAttributeValue(item, kAXSizeAttribute as CFString, &sizeValue) == .success,
                  let posAX = posValue,
                  let sizeAX = sizeValue else {
                continue
            }
            var origin = CGPoint.zero
            var size = CGSize.zero
            if AXValueGetValue(posAX as! AXValue, .cgPoint, &origin),
               AXValueGetValue(sizeAX as! AXValue, .cgSize, &size),
               size.width > 0, size.height > 0 {
                rects.append(CGRect(origin: origin, size: size))
            }
        }
        return rects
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
