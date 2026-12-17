import ApplicationServices
import Cocoa
import CoreGraphics
import os
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum Config {
        static let hoverDelay: TimeInterval = 0.09
        static let hoverTimerTolerance: TimeInterval = 0.002
        static let clickHoldDuration: TimeInterval = 0.008
        static let switchFollowUpDelay: TimeInterval = 0.055
        static let maxSwitchWaitAttempts = 5
        static let postClickVerifyDelay: TimeInterval = 0.14
        static let hoverJitterRadius: CGFloat = 3
        static let followUpCancelDistance: CGFloat = 12
        static let retriggerDistance: CGFloat = 10
        static let permissionPollInterval: TimeInterval = 1.0
        static let statusItemCacheTTL: TimeInterval = 0.4
        static let relaunchArg = "--relaunched-after-ax"
    }

    private let logger = Logger(subsystem: "com.doublethink.app", category: "hover")
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private let statusItemQueryQueue = DispatchQueue(label: "com.doublethink.ax-status-items", qos: .userInteractive)
    private var nextEventNumber: Int64 = 1

    private var statusItem: NSStatusItem?
    private var toggleHoverMenuItem: NSMenuItem?
    private var isHoverEnabled = true

    private var latencyActivity: NSObjectProtocol?
    private var hoverTimer: Timer?
    private var followUpTimer: Timer?
    private var postClickVerifyTimer: Timer?
    private var permissionPollTimer: Timer?
    private var accessibilityObserver: NSObjectProtocol?
    private var accessibilityCheckWorkItem: DispatchWorkItem?
    private var hasHandledAccessibilityTransition = false

    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?

    private var pendingHoverLocation: CGPoint?
    private var pendingHoverItem: MenuBarStatusItem?
    private var lastTriggerLocation: CGPoint?
    private var lastTriggeredItem: MenuBarStatusItem?
    private var followUpOriginLocation: CGPoint?
    private var followUpTargetItem: MenuBarStatusItem?

    private var cachedStatusItems: [MenuBarStatusItem] = []
    private var cachedStatusItemsTimestamp: TimeInterval = 0
    private var isRefreshingStatusItems = false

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
        cancelPostClickVerify()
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

        let headerTitle: String
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !version.isEmpty {
            headerTitle = "DoubleThink v\(version)"
        } else {
            headerTitle = "DoubleThink"
        }
        let headerItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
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
            cancelPostClickVerify()
            clearLastTrigger()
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
        refreshStatusItemsIfNeeded(force: true)

        if startCGEventTap() {
            logger.notice("CGEventTap mouse monitor active.")
            return
        }

        logger.warning("CGEventTap unavailable; falling back to NSEvent monitors.")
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
    }

    private func startCGEventTap() -> Bool {
        if eventTap != nil {
            return true
        }

        let mask = CGEventMask(1 << CGEventType.mouseMoved.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userInfo).takeUnretainedValue()

            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = delegate.eventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                    delegate.logger.warning("Re-enabled CGEventTap after disable event.")
                }
                return Unmanaged.passUnretained(event)
            }

            if type == .mouseMoved {
                DispatchQueue.main.async { [weak delegate] in
                    delegate?.handleMouseMove()
                }
            }

            return Unmanaged.passUnretained(event)
        }

        // Prefer HID-level tap so mouseMoved still arrives during another app's modal menu tracking.
        let tapLocations: [CGEventTapLocation] = [.cghidEventTap, .cgSessionEventTap]
        for location in tapLocations {
            if let tap = CGEvent.tapCreate(
                tap: location,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: userInfo
            ),
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) {
                eventTap = tap
                eventTapSource = source
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
                CGEvent.tapEnable(tap: tap, enable: true)
                return true
            }
        }

        return false
    }

    private func stopMonitoring() {
        if let source = eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            eventTapSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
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
        guard isHoverEnabled else {
            cancelPendingHover()
            cancelFollowUpClick()
            return
        }

        let mouseLoc = NSEvent.mouseLocation
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))

        guard let screen = MenuBarGeometry.screenContaining(point: mouseLoc, screens: screens),
              MenuBarGeometry.isPointInMenuBar(mouseLoc, screen: screen) else {
            clearLastTrigger()
            cancelPendingHover()
            cancelFollowUpClick()
            return
        }

        let isInRight = MenuBarGeometry.isPointInRightMenuBar(mouseLoc, screen: screen)
        let cgPoint = cgPointFromAppKit(mouseLoc, screens: screens)
        let currentItem = isInRight ? rightStatusItem(at: cgPoint, allowRefresh: true) : nil

        // Preserve an active follow-up switch check while the cursor remains on the same target item/spot.
        if followUpTimer != nil, !shouldCancelFollowUp(currentLoc: mouseLoc, currentItem: currentItem) {
            return
        }
        cancelFollowUpClick()

        guard let evaluation = evaluateMenuBarTarget(
            mouseLoc: mouseLoc,
            screens: screens,
            screen: screen,
            cgPoint: cgPoint,
            currentItem: currentItem,
            checkWindowState: false
        ) else {
            cancelPendingHover()
            return
        }

        if let activeTimer = hoverTimer, activeTimer.isValid,
           !MenuBarGeometry.shouldResetHoverTimer(
               currentPoint: evaluation.location,
               pendingHoverLocation: pendingHoverLocation,
               currentItem: evaluation.statusItem,
               pendingItem: pendingHoverItem,
               jitterRadius: Config.hoverJitterRadius
           ) {
            return
        }

        scheduleHoverTimer(at: evaluation.location, item: evaluation.statusItem)
    }

    private func shouldCancelFollowUp(currentLoc: CGPoint, currentItem: MenuBarStatusItem?) -> Bool {
        if let targetItem = followUpTargetItem, let currentItem {
            return currentItem != targetItem
        }
        guard let origin = followUpOriginLocation else {
            return true
        }
        return !MenuBarGeometry.isWithinRadius(currentLoc, origin, radius: Config.followUpCancelDistance)
    }

    private func scheduleHoverTimer(at location: CGPoint, item: MenuBarStatusItem?) {
        cancelPendingHover()
        pendingHoverLocation = location
        pendingHoverItem = item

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
        pendingHoverItem = nil
    }

    private func cancelFollowUpClick() {
        followUpTimer?.invalidate()
        followUpTimer = nil
        followUpOriginLocation = nil
        followUpTargetItem = nil
    }

    private func cancelPostClickVerify() {
        postClickVerifyTimer?.invalidate()
        postClickVerifyTimer = nil
    }

    private func clearLastTrigger() {
        lastTriggerLocation = nil
        lastTriggeredItem = nil
    }

    private func triggerHoverClickIfEligible() {
        let expectedItem = pendingHoverItem
        hoverTimer = nil
        pendingHoverLocation = nil
        pendingHoverItem = nil

        guard isHoverEnabled, NSEvent.pressedMouseButtons == 0 else {
            return
        }

        let liveLoc = NSEvent.mouseLocation
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        guard let screen = MenuBarGeometry.screenContaining(point: liveLoc, screens: screens),
              MenuBarGeometry.isPointInMenuBar(liveLoc, screen: screen) else {
            clearLastTrigger()
            return
        }

        let isInRight = MenuBarGeometry.isPointInRightMenuBar(liveLoc, screen: screen)
        let cgPoint = cgPointFromAppKit(liveLoc, screens: screens)
        let liveItem = isInRight ? rightStatusItem(at: cgPoint, allowRefresh: true) : nil

        // If the cursor moved onto a different item right as the timer fired, reschedule for the new item.
        if let expectedItem, liveItem != expectedItem {
            scheduleHoverTimer(at: liveLoc, item: liveItem)
            return
        }

        guard let evaluation = evaluateMenuBarTarget(
            mouseLoc: liveLoc,
            screens: screens,
            screen: screen,
            cgPoint: cgPoint,
            currentItem: liveItem,
            checkWindowState: true
        ) else {
            return
        }

        simulateClick(at: evaluation.location, screens: evaluation.screens)
        lastTriggerLocation = evaluation.location
        lastTriggeredItem = evaluation.statusItem

        if !evaluation.openMenuWindowIDs.isEmpty {
            scheduleFollowUpOpenCheck(
                at: evaluation.location,
                targetItem: evaluation.statusItem,
                previousWindowIDs: evaluation.openMenuWindowIDs,
                remainingAttempts: Config.maxSwitchWaitAttempts
            )
        } else if evaluation.statusItem == nil {
            // Only clear unknown-target triggers when nothing opens, never known item rects (e.g. the Clock).
            schedulePostClickVerify(expectedLocation: evaluation.location)
        }
    }

    private func scheduleFollowUpOpenCheck(
        at originLocation: CGPoint,
        targetItem: MenuBarStatusItem?,
        previousWindowIDs: Set<CGWindowID>,
        remainingAttempts: Int
    ) {
        cancelFollowUpClick()
        followUpOriginLocation = originLocation
        followUpTargetItem = targetItem

        let timer = Timer(timeInterval: Config.switchFollowUpDelay, repeats: false) { [weak self] _ in
            self?.performFollowUpOpenIfNeeded(
                originLocation: originLocation,
                targetItem: targetItem,
                previousWindowIDs: previousWindowIDs,
                remainingAttempts: remainingAttempts
            )
        }
        timer.tolerance = Config.hoverTimerTolerance
        RunLoop.main.add(timer, forMode: .common)
        followUpTimer = timer
    }

    private func performFollowUpOpenIfNeeded(
        originLocation: CGPoint,
        targetItem: MenuBarStatusItem?,
        previousWindowIDs: Set<CGWindowID>,
        remainingAttempts: Int
    ) {
        followUpTimer = nil

        guard isHoverEnabled,
              NSEvent.pressedMouseButtons == 0 else {
            cancelFollowUpClick()
            return
        }

        let currentLoc = NSEvent.mouseLocation
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        guard let screen = MenuBarGeometry.screenContaining(point: currentLoc, screens: screens),
              MenuBarGeometry.isPointInMenuBar(currentLoc, screen: screen) else {
            cancelFollowUpClick()
            return
        }

        let isInRight = MenuBarGeometry.isPointInRightMenuBar(currentLoc, screen: screen)
        let cgPoint = cgPointFromAppKit(currentLoc, screens: screens)
        let currentItem = isInRight ? rightStatusItem(at: cgPoint, allowRefresh: false) : nil

        let stillOnSameTarget: Bool
        if let targetItem, let currentItem {
            stillOnSameTarget = (targetItem == currentItem)
        } else {
            stillOnSameTarget = MenuBarGeometry.isWithinRadius(
                currentLoc,
                originLocation,
                radius: Config.followUpCancelDistance
            )
        }
        guard stillOnSameTarget else {
            cancelFollowUpClick()
            return
        }

        let openMenus = currentOpenMenus(for: screen)
        let decision = MenuBarGeometry.followUpDecision(
            openMenus: openMenus,
            previousWindowIDs: previousWindowIDs,
            remainingWaitAttempts: remainingAttempts
        )

        switch decision {
        case .openNow:
            cancelFollowUpClick()
            logger.debug("Follow-up opening click after previous menu closed.")
            simulateClick(at: currentLoc, screens: screens)
            lastTriggerLocation = currentLoc
            lastTriggeredItem = currentItem ?? targetItem
            if lastTriggeredItem == nil {
                schedulePostClickVerify(expectedLocation: currentLoc)
            }

        case .waitForPreviousMenuToClose:
            logger.debug("Follow-up waiting for previous menu to close (remaining=\(remainingAttempts, privacy: .public)).")
            scheduleFollowUpOpenCheck(
                at: originLocation,
                targetItem: targetItem,
                previousWindowIDs: previousWindowIDs,
                remainingAttempts: remainingAttempts - 1
            )

        case .abort:
            cancelFollowUpClick()
            if openMenus.isEmpty, targetItem == nil, lastTriggerLocation == originLocation {
                clearLastTrigger()
            }
        }
    }

    private func schedulePostClickVerify(expectedLocation: CGPoint) {
        cancelPostClickVerify()
        let timer = Timer(timeInterval: Config.postClickVerifyDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.postClickVerifyTimer = nil

            guard self.lastTriggeredItem == nil, self.lastTriggerLocation == expectedLocation else {
                return
            }

            let currentLoc = NSEvent.mouseLocation
            let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
            guard let screen = MenuBarGeometry.screenContaining(point: currentLoc, screens: screens),
                  MenuBarGeometry.isPointInMenuBar(currentLoc, screen: screen) else {
                return
            }

            if self.currentOpenMenus(for: screen).isEmpty {
                self.clearLastTrigger()
                self.logger.debug("Cleared lastTriggerLocation: no menu opened after click.")
            }
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        postClickVerifyTimer = timer
    }

    private func currentOpenMenus(for screen: ScreenMetrics) -> [OpenMenuWindow] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return MenuBarGeometry.openMenuAndPopoverWindows(
            in: windowList,
            popupMenuLayer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
            statusLayer: Int(CGWindowLevelForKey(.statusWindow)),
            menuBarHeight: screen.menuBarHeight,
            screenWidth: screen.frame.width,
            rightAreaMinX: screen.auxiliaryTopRightArea?.minX,
            notchGapHorizontalRange: screen.notchGapHorizontalRange
        )
    }

    private struct MenuBarEvaluation {
        let location: CGPoint
        let screens: [ScreenMetrics]
        let statusItem: MenuBarStatusItem?
        let openMenuWindowIDs: Set<CGWindowID>
    }

    private func evaluateMenuBarTarget(
        mouseLoc: CGPoint,
        screens: [ScreenMetrics],
        screen: ScreenMetrics,
        cgPoint: CGPoint,
        currentItem: MenuBarStatusItem?,
        checkWindowState: Bool
    ) -> MenuBarEvaluation? {
        guard NSEvent.pressedMouseButtons == 0 else {
            return nil
        }

        if currentItem == nil,
           MenuBarGeometry.isPointInRightMenuBar(mouseLoc, screen: screen),
           MenuBarGeometry.isPointInTightGapBetweenStatusItems(cgPoint, in: cachedStatusItems) {
            if checkWindowState {
                logger.debug("Skipping hover: cursor in tight inter-icon gap.")
            }
            return nil
        }

        guard !MenuBarGeometry.shouldSuppressForLastTrigger(
            currentAppKitPoint: mouseLoc,
            currentCGPoint: cgPoint,
            currentItem: currentItem,
            lastTriggerAppKitPoint: lastTriggerLocation,
            lastTriggeredItem: lastTriggeredItem,
            fallbackRadius: Config.retriggerDistance
        ) else {
            if checkWindowState {
                logger.debug("Suppressed hover: cursor remains on last triggered item.")
            }
            return nil
        }

        guard checkWindowState else {
            return MenuBarEvaluation(
                location: mouseLoc,
                screens: screens,
                statusItem: currentItem,
                openMenuWindowIDs: []
            )
        }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return MenuBarEvaluation(
                location: mouseLoc,
                screens: screens,
                statusItem: currentItem,
                openMenuWindowIDs: []
            )
        }

        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        let openMenus = MenuBarGeometry.openMenuAndPopoverWindows(
            in: windowList,
            popupMenuLayer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
            statusLayer: statusLayer,
            menuBarHeight: screen.menuBarHeight,
            screenWidth: screen.frame.width,
            rightAreaMinX: screen.auxiliaryTopRightArea?.minX,
            notchGapHorizontalRange: screen.notchGapHorizontalRange
        )

        if !openMenus.isEmpty {
            let isInRight = MenuBarGeometry.isPointInRightMenuBar(mouseLoc, screen: screen)
            let isOverAppleRight = isInRight && (currentItem?.isAppleItem ?? false)
            let isOverClock = isInRight && currentItem.map {
                MenuBarGeometry.isClockStatusItem($0, screenWidth: screen.frame.width)
            } ?? false
            if MenuBarGeometry.shouldSkipClickForOpenMenus(
                openMenus: openMenus,
                isInRightMenuBar: isInRight,
                isCursorOverAppleRightItem: isOverAppleRight,
                isCursorOverClockItem: isOverClock
            ) {
                logger.debug("Skipping hover click: native hover-switching active.")
                return nil
            }
        }

        if MenuBarGeometry.isPointOverExpandedOverlay(
            cgPoint: cgPoint,
            in: windowList,
            minimumLayer: statusLayer,
            menuBarHeight: screen.menuBarHeight,
            ignoringWindowIDs: Set(openMenus.map(\.windowID))
        ) {
            logger.debug("Skipping hover click: cursor is over an expanded overlay or notch panel.")
            return nil
        }

        return MenuBarEvaluation(
            location: mouseLoc,
            screens: screens,
            statusItem: currentItem,
            openMenuWindowIDs: Set(openMenus.map(\.windowID))
        )
    }

    // MARK: - Status Item Geometry (AXExtrasMenuBar)

    private func cgPointFromAppKit(_ nsLoc: CGPoint, screens: [ScreenMetrics]) -> CGPoint {
        let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens)
            ?? CGDisplayBounds(CGMainDisplayID()).height
        return MenuBarGeometry.cgPoint(fromAppKit: nsLoc, primaryScreenHeight: primaryHeight)
    }

    private func rightStatusItem(at cgPoint: CGPoint, allowRefresh: Bool) -> MenuBarStatusItem? {
        if allowRefresh {
            refreshStatusItemsIfNeeded(force: false)
        }
        return MenuBarGeometry.statusItem(at: cgPoint, in: cachedStatusItems)
    }

    private func refreshStatusItemsIfNeeded(force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let ttl = force ? 0.15 : Config.statusItemCacheTTL
        guard !isRefreshingStatusItems, now - cachedStatusItemsTimestamp > ttl else {
            return
        }
        isRefreshingStatusItems = true
        let currentPID = ProcessInfo.processInfo.processIdentifier
        statusItemQueryQueue.async { [weak self] in
            let items = Self.queryRightSideStatusItems(excludingPID: currentPID)
            DispatchQueue.main.async {
                guard let self else { return }
                self.cachedStatusItems = items
                self.cachedStatusItemsTimestamp = ProcessInfo.processInfo.systemUptime
                self.isRefreshingStatusItems = false
            }
        }
    }

    private static func queryRightSideStatusItems(excludingPID currentPID: pid_t) -> [MenuBarStatusItem] {
        var items: [MenuBarStatusItem] = []

        let agentPIDs = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
                .map(\.processIdentifier)
        )

        for pid in agentPIDs {
            items.append(contentsOf: queryExtrasMenuBarItems(for: pid, isAppleItem: true))
        }

        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            if pid == currentPID || agentPIDs.contains(pid) || app.activationPolicy == .prohibited {
                continue
            }
            items.append(contentsOf: queryExtrasMenuBarItems(for: pid, isAppleItem: false))
        }

        return items
    }

    private static func queryExtrasMenuBarItems(for pid: pid_t, isAppleItem: Bool) -> [MenuBarStatusItem] {
        let appAX = AXUIElementCreateApplication(pid)
        var extrasBar: AnyObject?
        guard AXUIElementCopyAttributeValue(appAX, kAXExtrasMenuBarAttribute as CFString, &extrasBar) == .success,
              let barElement = extrasBar else {
            return []
        }

        var children: AnyObject?
        guard AXUIElementCopyAttributeValue(barElement as! AXUIElement, kAXChildrenAttribute as CFString, &children) == .success,
              let elements = children as? [AXUIElement] else {
            return []
        }

        var results: [MenuBarStatusItem] = []
        for element in elements {
            var posValue: AnyObject?
            var sizeValue: AnyObject?
            guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
                  AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
                  let posAX = posValue,
                  let sizeAX = sizeValue else {
                continue
            }

            var origin = CGPoint.zero
            var size = CGSize.zero
            if AXValueGetValue(posAX as! AXValue, .cgPoint, &origin),
               AXValueGetValue(sizeAX as! AXValue, .cgSize, &size),
               size.width > 0, size.height > 0 {
                results.append(MenuBarStatusItem(
                    rect: CGRect(origin: origin, size: size),
                    isAppleItem: isAppleItem,
                    ownerPID: pid
                ))
            }
        }
        return results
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
        logger.debug("Click posted at (\(cgLoc.x, privacy: .public), \(cgLoc.y, privacy: .public)).")
    }
}
