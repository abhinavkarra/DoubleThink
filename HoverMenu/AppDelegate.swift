import ApplicationServices
import Cocoa
import CoreGraphics
import os
import ServiceManagement
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSPopoverDelegate {
    private enum Config {
        static let hoverDelay: TimeInterval = 0.11
        static let scrubHoverDelay: TimeInterval = 0.025
        static let hoverTimerTolerance: TimeInterval = 0.002
        static let clickHoldDuration: TimeInterval = 0.012
        static let switchFollowUpDelay: TimeInterval = 0.025
        static let maxSwitchWaitAttempts = 30
        static let postClickVerifyDelay: TimeInterval = 0.09
        static let hoverJitterRadius: CGFloat = 4
        static let followUpCancelDistance: CGFloat = 12
        static let unmappedFollowUpCancelDistance: CGFloat = 26
        static let retriggerDistance: CGFloat = 10
        static let stationaryShiftGuardRadius: CGFloat = 6
        static let clockToggleCooldown: TimeInterval = 0.65
        static let fadeWaitMinimumAlpha: Double = 0.45
        static let hotCornerExclusionSize: CGFloat = 6
        static let clockFallbackRegionWidth: CGFloat = 150
        static let permissionPollInterval: TimeInterval = 1.0
        static let statusItemCacheTTL: TimeInterval = 0.25
        static let expandedSpacerLength: CGFloat = 14
        static let autoCollapseDelay: TimeInterval = 1.5
        static let autoCollapseRetryDelay: TimeInterval = 0.6
        static let mainAutosaveName = "DoubleThinkMain"
        static let spacerAutosaveName = "DoubleThinkSpacer"
        static let groupCollapsedDefaultsKey = "DoubleThink.isGroupCollapsed"
        static let autoCollapseDefaultsKey = "DoubleThink.isAutoCollapseEnabled"
        static let relaunchArg = "--relaunched-after-ax"
    }

    private let logger = Logger(subsystem: "com.doublethink.app", category: "hover")
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private let statusItemQueryQueue = DispatchQueue(label: "com.doublethink.ax-status-items", qos: .userInteractive)
    private var nextEventNumber: Int64 = 1

    private let updateManager = UpdateManager()
    private var statusItem: NSStatusItem?
    private var spacerItem: NSStatusItem?
    private var controlPopover: NSPopover?
    private var interfaceModel: DoubleThinkInterfaceModel?
    private var popoverRefreshTimer: Timer?
    private var mainWindowMoveObserver: NSObjectProtocol?
    private var autoCollapseTimer: Timer?
    private var isHoverEnabled = true
    private var isGroupCollapsed = false
    private var isAutoCollapseEnabled = true
    private var expandedViaHover = false
    private var suppressOwnMenuUntilLeavingMainItem = false

    private var latencyActivity: NSObjectProtocol?
    private var hoverTimer: Timer?
    private var followUpTimer: Timer?
    private var postClickVerifyTimer: Timer?
    private var permissionPollTimer: Timer?
    private var accessibilityObserver: NSObjectProtocol?
    private var accessibilityCheckWorkItem: DispatchWorkItem?
    private var hasHandledAccessibilityTransition = false
    private var workspaceObservers: [NSObjectProtocol] = []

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
    private var isRightBarScrubActive = false
    private var isOwnMenuOpen = false
    private var interactionGeneration: UInt64 = 0
    private var clockToggleCooldownUntil: TimeInterval = 0
    private var suppressStationaryRetriggerOrigin: CGPoint?
    private var lastObservedOpenMenuWindowIDs: Set<CGWindowID> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Avoid prompting for Accessibility or registering Login Items when hosted by XCTest.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        terminateDuplicateInstances()
        setupStatusItem()
        setupUpdater()
        observeWorkspaceTransitions()
        registerLaunchAtLoginIfNeeded()
        requestAccessibilityAndStartMonitoring()
    }

    func applicationWillTerminate(_ notification: Notification) {
        updateManager.stop()
        cancelAutoCollapseTimer()
        cancelPendingHover()
        cancelFollowUpClick()
        cancelPostClickVerify()
        stopMainWindowMoveObserver()
        stopWorkspaceObservers()
        stopPermissionObservers()
        stopMonitoring()
    }

    private func observeWorkspaceTransitions() {
        let notificationCenter = NSWorkspace.shared.notificationCenter
        let appObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleApplicationActivation()
        }
        let spaceObserver = notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWorkspaceOrSpaceChange()
        }
        workspaceObservers = [appObserver, spaceObserver]
    }

    private func handleApplicationActivation() {
        let mouseLoc = NSEvent.mouseLocation
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        // Opening/closing an app-activating menu bar popover (e.g. a system monitor) triggers
        // didActivateApplicationNotification while the pointer is still in the menu bar; keep
        // lastTrigger intact so it cannot loop open/closed on a stationary cursor.
        if let screen = effectiveScreenMetrics(containing: mouseLoc, screens: screens),
           MenuBarGeometry.isPointInMenuBar(mouseLoc, screen: screen) {
            if isHoverEnabled {
                refreshStatusItemsIfNeeded(force: true)
            }
            return
        }
        handleWorkspaceOrSpaceChange()
    }

    private func stopWorkspaceObservers() {
        let notificationCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    private func handleWorkspaceOrSpaceChange() {
        interactionGeneration &+= 1
        invalidateStatusItemsCache()
        isRightBarScrubActive = false
        clockToggleCooldownUntil = 0
        suppressStationaryRetriggerOrigin = nil
        lastObservedOpenMenuWindowIDs.removeAll()
        clearLastTrigger()
        cancelPendingHover()
        cancelFollowUpClick()
        cancelPostClickVerify()
        if isHoverEnabled {
            refreshStatusItemsIfNeeded(force: true)
        }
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
        let defaults = UserDefaults.standard
        isGroupCollapsed = defaults.bool(forKey: Config.groupCollapsedDefaultsKey)
        if defaults.object(forKey: Config.autoCollapseDefaultsKey) != nil {
            isAutoCollapseEnabled = defaults.bool(forKey: Config.autoCollapseDefaultsKey)
        } else {
            isAutoCollapseEnabled = true
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = Config.mainAutosaveName
        if let button = item.button {
            let image = NSImage(systemSymbolName: "brain", accessibilityDescription: "DoubleThink")
            image?.isTemplate = true
            button.image = image
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            if let window = button.window {
                mainWindowMoveObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didMoveNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    self?.handleMainStatusItemMoved()
                }
            }
        }
        statusItem = item
        setupControlPopover()
        createSpacerItem()
        updateStatusItemUI()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.ensureSpacerPositionedLeftOfMainItem()
            self.applySpacerCollapseState()
            self.refreshStatusItemsIfNeeded(force: true)
        }
    }

    private func setupControlPopover() {
        let model = DoubleThinkInterfaceModel(
            updateManager: updateManager,
            isAccessibilityTrusted: AXIsProcessTrusted(),
            isHoverEnabled: isHoverEnabled,
            supportsGrouping: true,
            isGroupCollapsed: isGroupCollapsed,
            isAutoCollapseEnabled: isAutoCollapseEnabled,
            isLaunchAtLoginEnabled: SMAppService.mainApp.status == .enabled
        )
        model.onSetHoverEnabled = { [weak self] enabled in
            self?.setHoverEnabled(enabled)
        }
        model.onSetGroupCollapsed = { [weak self] collapsed in
            guard let self else { return }
            self.expandedViaHover = false
            self.cancelAutoCollapseTimer()
            self.setGroupedItemsCollapsed(collapsed, viaHover: false)
        }
        model.onSetAutoCollapseEnabled = { [weak self] enabled in
            self?.setAutoCollapseEnabled(enabled)
        }
        model.onSetLaunchAtLoginEnabled = { [weak self] enabled in
            self?.setLaunchAtLoginEnabled(enabled)
        }
        model.onOpenAccessibilitySettings = { [weak self] in
            self?.openAccessibilitySettings()
        }
        model.onRelaunch = { [weak self] in
            self?.closeControlPopover()
            self?.relaunchApp()
        }
        model.onQuit = { [weak self] in
            self?.quitApp()
        }
        interfaceModel = model

        let rootView = DoubleThinkControlView(model: model, updateManager: updateManager)
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = [.preferredContentSize]

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.appearance = nil
        popover.delegate = self
        popover.contentViewController = hostingController
        controlPopover = popover
    }

    private func createSpacerItem() {
        if let existing = spacerItem {
            NSStatusBar.system.removeStatusItem(existing)
            spacerItem = nil
        }

        let spacer = NSStatusBar.system.statusItem(withLength: Config.expandedSpacerLength)
        spacer.autosaveName = Config.spacerAutosaveName
        configureSpacerButton(spacer, collapsed: false)
        spacerItem = spacer
    }

    private func configureSpacerButton(_ spacer: NSStatusItem, collapsed: Bool) {
        guard let button = spacer.button else { return }
        if collapsed {
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
        } else {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor.tertiaryLabelColor
            ]
            button.attributedTitle = NSAttributedString(string: "•", attributes: attributes)
        }
        button.image = nil
        button.isEnabled = false
        button.window?.ignoresMouseEvents = true
    }

    private func computedCollapsedSpacerLength() -> CGFloat {
        guard let mainWindow = statusItem?.button?.window else {
            return 420
        }
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        let screen = MenuBarGeometry.screenContaining(point: mainWindow.frame.origin, screens: screens)
            ?? NSScreen.main.map(ScreenMetrics.init(screen:))
        guard let screen else {
            return 420
        }
        return MenuBarGeometry.collapsedSpacerLength(
            for: screen,
            mainFrame: mainWindow.frame,
            expandedLength: Config.expandedSpacerLength
        )
    }

    private func applySpacerCollapseState() {
        guard let spacer = spacerItem else { return }
        if isGroupCollapsed {
            configureSpacerButton(spacer, collapsed: true)
            spacer.length = computedCollapsedSpacerLength()
        } else {
            configureSpacerButton(spacer, collapsed: false)
            spacer.length = Config.expandedSpacerLength
        }
    }

    private func stopMainWindowMoveObserver() {
        if let observer = mainWindowMoveObserver {
            NotificationCenter.default.removeObserver(observer)
            mainWindowMoveObserver = nil
        }
    }

    private func handleMainStatusItemMoved() {
        if isGroupCollapsed {
            applySpacerCollapseState()
        } else {
            ensureSpacerPositionedLeftOfMainItem()
        }
        refreshStatusItemsIfNeeded(force: true)
    }

    private func ensureSpacerPositionedLeftOfMainItem() {
        guard !isGroupCollapsed,
              let mainWindow = statusItem?.button?.window,
              let spacerWindow = spacerItem?.button?.window,
              mainWindow.frame.width > 0,
              spacerWindow.frame.width > 0 else {
            return
        }

        // If the user Cmd-dragged DoubleThink's brain icon across other items and left the spacer
        // on the right side, re-anchor the spacer immediately to the left of the brain icon.
        if !MenuBarGeometry.isSpacerPositionedLeftOfMainItem(
            spacerFrame: spacerWindow.frame,
            mainFrame: mainWindow.frame
        ) {
            let defaults = UserDefaults.standard
            let mainPosKey = "NSStatusItem Preferred Position \(Config.mainAutosaveName)"
            let spacerPosKey = "NSStatusItem Preferred Position \(Config.spacerAutosaveName)"
            if let mainPos = defaults.object(forKey: mainPosKey) as? Double {
                defaults.set(mainPos + 1.0, forKey: spacerPosKey)
            } else {
                defaults.removeObject(forKey: spacerPosKey)
            }
            createSpacerItem()
            applySpacerCollapseState()
        }
    }

    private func updateStatusItemUI() {
        syncInterfaceModel()

        if let button = statusItem?.button {
            button.appearsDisabled = !isHoverEnabled
            let groupState = isGroupCollapsed ? "Grouped items hidden" : "Grouped items visible"
            button.toolTip = "DoubleThink (\(groupState)) — Click for controls • Right-click to toggle group"
        }
    }

    private func syncInterfaceModel() {
        guard let interfaceModel else { return }
        interfaceModel.isAccessibilityTrusted = AXIsProcessTrusted()
        interfaceModel.isHoverEnabled = isHoverEnabled
        interfaceModel.isGroupCollapsed = isGroupCollapsed
        interfaceModel.isAutoCollapseEnabled = isAutoCollapseEnabled
        interfaceModel.groupedItemsCount = countGroupedItemsLeftOfBrain()
        interfaceModel.isLaunchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    private func countGroupedItemsLeftOfBrain() -> Int {
        guard let mainWindow = statusItem?.button?.window else { return 0 }
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        guard let screen = MenuBarGeometry.screenContaining(point: mainWindow.frame.origin, screens: screens),
              let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens) else {
            return 0
        }
        let mainMinX = mainWindow.frame.minX
        let spacerMinX = spacerItem?.button?.window?.frame.minX ?? mainMinX
        let boundaryX = min(mainMinX, spacerMinX)
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let rightTrackMinX = screen.auxiliaryTopRightArea?.minX ?? screen.frame.midX
        let menuTopY = primaryHeight - screen.frame.maxY

        return cachedStatusItems.filter { item in
            item.ownerPID != currentPID &&
            item.rect.midX >= rightTrackMinX &&
            item.rect.midX < boundaryX &&
            item.rect.minY <= menuTopY + screen.menuBarHeight + 8
        }.count
    }

    @objc private func handleStatusItemClick(_ sender: Any?) {
        let currentEvent = NSApp.currentEvent
        let isSecondary = currentEvent?.type == .rightMouseUp ||
                          currentEvent?.type == .rightMouseDown ||
                          (currentEvent?.modifierFlags.contains(.control) ?? false)
        if isSecondary {
            closeControlPopover()
            expandedViaHover = false
            cancelAutoCollapseTimer()
            setGroupedItemsCollapsed(!isGroupCollapsed, viaHover: false)
            return
        }
        toggleControlPopover()
    }

    private func setAutoCollapseEnabled(_ enabled: Bool) {
        guard isAutoCollapseEnabled != enabled else { return }
        isAutoCollapseEnabled = enabled
        UserDefaults.standard.set(isAutoCollapseEnabled, forKey: Config.autoCollapseDefaultsKey)
        if !isAutoCollapseEnabled {
            cancelAutoCollapseTimer()
        }
        updateStatusItemUI()
    }

    private func toggleControlPopover() {
        if controlPopover?.isShown == true {
            closeControlPopover()
        } else {
            openOwnMenu()
        }
    }

    private func openOwnMenu() {
        guard let button = statusItem?.button, let popover = controlPopover else {
            return
        }
        guard !popover.isShown else { return }
        cancelAutoCollapseTimer()
        updateStatusItemUI()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func closeControlPopover() {
        stopPopoverRefreshTimer()
        if controlPopover?.isShown == true {
            controlPopover?.performClose(nil)
        }
    }

    private func startPopoverRefreshTimer() {
        stopPopoverRefreshTimer()
        let timer = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in
            self?.syncInterfaceModel()
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        popoverRefreshTimer = timer
    }

    private func stopPopoverRefreshTimer() {
        popoverRefreshTimer?.invalidate()
        popoverRefreshTimer = nil
    }

    private func openAccessibilitySettings() {
        closeControlPopover()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func setupUpdater() {
        updateManager.canInstallAutomaticallyNow = { [weak self] in
            guard let self, !self.isOwnMenuOpen else { return false }
            let mouseLoc = NSEvent.mouseLocation
            let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
            if let screen = self.effectiveScreenMetrics(containing: mouseLoc, screens: screens),
               MenuBarGeometry.isPointInMenuBar(mouseLoc, screen: screen) {
                return false
            }
            return true
        }
        updateManager.start()
    }

    private func setGroupedItemsCollapsed(_ collapsed: Bool, viaHover: Bool) {
        isGroupCollapsed = collapsed
        expandedViaHover = (!collapsed && viaHover)
        suppressOwnMenuUntilLeavingMainItem = (!collapsed && viaHover)
        UserDefaults.standard.set(collapsed, forKey: Config.groupCollapsedDefaultsKey)

        if collapsed {
            cancelAutoCollapseTimer()
            ensureSpacerPositionedLeftOfMainItem()
            applySpacerCollapseState()
        } else {
            applySpacerCollapseState()
            ensureSpacerPositionedLeftOfMainItem()
        }

        updateStatusItemUI()
        refreshStatusItemsIfNeeded(force: true)
    }

    private func scheduleAutoCollapseIfNeeded() {
        guard expandedViaHover, isAutoCollapseEnabled, !isGroupCollapsed else {
            return
        }
        cancelAutoCollapseTimer()
        let timer = Timer(timeInterval: Config.autoCollapseDelay, repeats: false) { [weak self] _ in
            self?.attemptAutoCollapse()
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        autoCollapseTimer = timer
    }

    private func cancelAutoCollapseTimer() {
        autoCollapseTimer?.invalidate()
        autoCollapseTimer = nil
    }

    private func attemptAutoCollapse() {
        autoCollapseTimer = nil
        guard expandedViaHover, isAutoCollapseEnabled, !isGroupCollapsed else {
            return
        }

        let mouseLoc = NSEvent.mouseLocation
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        if let screen = effectiveScreenMetrics(containing: mouseLoc, screens: screens) {
            if MenuBarGeometry.isPointInMenuBar(mouseLoc, screen: screen) {
                return
            }
            if isOwnMenuOpen || !currentOpenMenus(for: screen).isEmpty {
                let retryTimer = Timer(timeInterval: Config.autoCollapseRetryDelay, repeats: false) { [weak self] _ in
                    self?.attemptAutoCollapse()
                }
                retryTimer.tolerance = 0.05
                RunLoop.main.add(retryTimer, forMode: .common)
                autoCollapseTimer = retryTimer
                return
            }
        }

        setGroupedItemsCollapsed(true, viaHover: false)
    }

    func popoverWillShow(_ notification: Notification) {
        isOwnMenuOpen = true
        cancelAutoCollapseTimer()
        updateStatusItemUI()
        startPopoverRefreshTimer()
    }

    func popoverDidClose(_ notification: Notification) {
        isOwnMenuOpen = false
        stopPopoverRefreshTimer()
        updateStatusItemUI()
        scheduleAutoCollapseIfNeeded()
    }

    private func setHoverEnabled(_ enabled: Bool) {
        guard isHoverEnabled != enabled else { return }
        isHoverEnabled = enabled
        updateStatusItemUI()

        if isHoverEnabled {
            beginLowLatencyActivityIfNeeded()
        } else {
            cancelAutoCollapseTimer()
            interactionGeneration &+= 1
            isRightBarScrubActive = false
            clockToggleCooldownUntil = 0
            suppressStationaryRetriggerOrigin = nil
            suppressOwnMenuUntilLeavingMainItem = false
            cancelPendingHover()
            cancelFollowUpClick()
            cancelPostClickVerify()
            clearLastTrigger()
            endLowLatencyActivity()
        }
    }

    private func setLaunchAtLoginEnabled(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled {
                    try service.register()
                }
            } else if service.status == .enabled {
                try service.unregister()
            }
        } catch {
            logger.error("Unable to update Launch at Login: \(error.localizedDescription, privacy: .public)")
        }
        syncInterfaceModel()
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

        guard let screen = effectiveScreenMetrics(containing: mouseLoc, screens: screens),
              MenuBarGeometry.isPointInMenuBar(mouseLoc, screen: screen) else {
            interactionGeneration &+= 1
            isRightBarScrubActive = false
            clockToggleCooldownUntil = 0
            suppressStationaryRetriggerOrigin = nil
            suppressOwnMenuUntilLeavingMainItem = false
            clearLastTrigger()
            cancelPendingHover()
            cancelFollowUpClick()
            cancelPostClickVerify()
            scheduleAutoCollapseIfNeeded()
            return
        }
        cancelAutoCollapseTimer()

        if let stationaryOrigin = suppressStationaryRetriggerOrigin,
           !MenuBarGeometry.isWithinRadius(mouseLoc, stationaryOrigin, radius: Config.stationaryShiftGuardRadius) {
            suppressStationaryRetriggerOrigin = nil
        }

        let isInRight = MenuBarGeometry.isPointInRightMenuBar(mouseLoc, screen: screen)
        let cgPoint = cgPointFromAppKit(mouseLoc, screens: screens)
        let currentItem = isInRight ? rightStatusItem(at: cgPoint, allowRefresh: true) : nil
        let currentPID = ProcessInfo.processInfo.processIdentifier
        if currentItem?.ownerPID != currentPID {
            suppressOwnMenuUntilLeavingMainItem = false
        }

        if currentItem != nil && !isClockItem(currentItem, screenWidth: screen.frame.width) {
            clockToggleCooldownUntil = 0
        }

        // Preserve an active follow-up switch check while the cursor remains on the same target item/spot.
        if followUpTimer != nil, !shouldCancelFollowUp(currentLoc: mouseLoc, currentItem: currentItem) {
            return
        }
        let stayedOnTriggeredItem = (lastTriggeredItem != nil && currentItem == lastTriggeredItem)
        if followUpTimer != nil || (currentItem != pendingHoverItem && !stayedOnTriggeredItem) {
            interactionGeneration &+= 1
            cancelFollowUpClick()
            cancelPostClickVerify()
        }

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

        let delay = (isInRight && isRightBarScrubActive) ? Config.scrubHoverDelay : Config.hoverDelay
        scheduleHoverTimer(at: evaluation.location, item: evaluation.statusItem, delay: delay)
    }

    private func shouldCancelFollowUp(currentLoc: CGPoint, currentItem: MenuBarStatusItem?) -> Bool {
        if followUpTargetItem != currentItem {
            return true
        }
        if followUpTargetItem != nil {
            return false
        }
        guard let origin = followUpOriginLocation else {
            return true
        }
        return !MenuBarGeometry.isWithinRadius(currentLoc, origin, radius: Config.unmappedFollowUpCancelDistance)
    }

    private func scheduleHoverTimer(at location: CGPoint, item: MenuBarStatusItem?, delay: TimeInterval = Config.hoverDelay) {
        cancelPendingHover()
        pendingHoverLocation = location
        pendingHoverItem = item
        let generation = interactionGeneration

        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            self?.triggerHoverClickIfEligible(expectedGeneration: generation)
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

    private func triggerHoverClickIfEligible(expectedGeneration: UInt64) {
        let expectedItem = pendingHoverItem
        hoverTimer = nil
        pendingHoverLocation = nil
        pendingHoverItem = nil

        guard expectedGeneration == interactionGeneration,
              isHoverEnabled,
              NSEvent.pressedMouseButtons == 0 else {
            return
        }

        let liveLoc = NSEvent.mouseLocation
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        guard let screen = effectiveScreenMetrics(containing: liveLoc, screens: screens),
              MenuBarGeometry.isPointInMenuBar(liveLoc, screen: screen) else {
            clearLastTrigger()
            return
        }

        let isInRight = MenuBarGeometry.isPointInRightMenuBar(liveLoc, screen: screen)
        let cgPoint = cgPointFromAppKit(liveLoc, screens: screens)
        if isInRight {
            refreshStatusItemsSynchronouslyIfNeeded(maxAge: 0.6)
        }
        let liveItem = isInRight ? rightStatusItem(at: cgPoint, allowRefresh: false) : nil

        // If the cursor moved onto a different item right as the timer fired, reschedule cleanly for the new item.
        if let expectedItem, liveItem != expectedItem {
            interactionGeneration &+= 1
            let delay = (isInRight && isRightBarScrubActive) ? Config.scrubHoverDelay : Config.hoverDelay
            scheduleHoverTimer(at: liveLoc, item: liveItem, delay: delay)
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

        let currentPID = ProcessInfo.processInfo.processIdentifier
        if isOwnMenuOpen, evaluation.statusItem?.ownerPID != currentPID {
            closeControlPopover()
            isOwnMenuOpen = false
            lastTriggerLocation = evaluation.location
            lastTriggeredItem = evaluation.statusItem
            if isInRight {
                isRightBarScrubActive = true
            }
            scheduleFollowUpOpenCheck(
                at: evaluation.location,
                targetItem: evaluation.statusItem,
                previousWindowIDs: evaluation.openMenuWindowIDs,
                remainingAttempts: Config.maxSwitchWaitAttempts,
                generation: expectedGeneration
            )
            return
        }

        if evaluation.statusItem?.ownerPID == currentPID {
            handleOwnStatusItemHover(
                location: evaluation.location,
                item: evaluation.statusItem,
                openMenuWindowIDs: evaluation.openMenuWindowIDs,
                screens: evaluation.screens,
                generation: expectedGeneration
            )
            return
        }

        simulateClick(at: evaluation.location, screens: evaluation.screens)
        lastTriggerLocation = evaluation.location
        lastTriggeredItem = evaluation.statusItem
        if isInRight {
            isRightBarScrubActive = true
        }
        let targetIsClock = isClockTarget(
            evaluation.statusItem,
            cgPoint: cgPoint,
            screen: screen,
            screens: evaluation.screens
        )

        if !evaluation.openMenuWindowIDs.isEmpty {
            scheduleFollowUpOpenCheck(
                at: evaluation.location,
                targetItem: evaluation.statusItem,
                previousWindowIDs: evaluation.openMenuWindowIDs,
                remainingAttempts: Config.maxSwitchWaitAttempts,
                generation: expectedGeneration
            )
        } else if targetIsClock {
            clockToggleCooldownUntil = ProcessInfo.processInfo.systemUptime + Config.clockToggleCooldown
        } else {
            schedulePostClickVerify(
                expectedLocation: evaluation.location,
                expectedItem: evaluation.statusItem,
                allowRecoveryRetry: false,
                generation: expectedGeneration
            )
        }
    }

    private func scheduleFollowUpOpenCheck(
        at originLocation: CGPoint,
        targetItem: MenuBarStatusItem?,
        previousWindowIDs: Set<CGWindowID>,
        remainingAttempts: Int,
        generation: UInt64
    ) {
        cancelFollowUpClick()
        followUpOriginLocation = originLocation
        followUpTargetItem = targetItem

        let timer = Timer(timeInterval: Config.switchFollowUpDelay, repeats: false) { [weak self] _ in
            self?.performFollowUpOpenIfNeeded(
                originLocation: originLocation,
                targetItem: targetItem,
                previousWindowIDs: previousWindowIDs,
                remainingAttempts: remainingAttempts,
                generation: generation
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
        remainingAttempts: Int,
        generation: UInt64
    ) {
        followUpTimer = nil

        guard generation == interactionGeneration,
              isHoverEnabled,
              NSEvent.pressedMouseButtons == 0 else {
            cancelFollowUpClick()
            return
        }

        let currentLoc = NSEvent.mouseLocation
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        guard let screen = effectiveScreenMetrics(containing: currentLoc, screens: screens),
              MenuBarGeometry.isPointInMenuBar(currentLoc, screen: screen) else {
            cancelFollowUpClick()
            return
        }

        let isInRight = MenuBarGeometry.isPointInRightMenuBar(currentLoc, screen: screen)
        let cgPoint = cgPointFromAppKit(currentLoc, screens: screens)
        if isInRight {
            refreshStatusItemsSynchronouslyIfNeeded(maxAge: 0.6)
        }
        let currentItem = isInRight ? rightStatusItem(at: cgPoint, allowRefresh: false) : nil

        let stillOnSameTarget: Bool
        if targetItem != currentItem {
            stillOnSameTarget = false
        } else if targetItem != nil {
            stillOnSameTarget = true
        } else {
            stillOnSameTarget = MenuBarGeometry.isWithinRadius(
                currentLoc,
                originLocation,
                radius: Config.unmappedFollowUpCancelDistance
            )
        }
        guard stillOnSameTarget else {
            cancelFollowUpClick()
            return
        }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let windowList = (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]) ?? []
        let popupLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let openMenus = MenuBarGeometry.openMenuAndPopoverWindows(
            in: windowList,
            popupMenuLayer: popupLayer,
            statusLayer: Int(CGWindowLevelForKey(.statusWindow)),
            menuBarHeight: screen.menuBarHeight,
            screenWidth: screen.frame.width,
            rightAreaMinX: screen.auxiliaryTopRightArea?.minX,
            notchGapHorizontalRange: screen.notchGapHorizontalRange,
            statusItemOwnerPIDs: Set(cachedStatusItems.map(\.ownerPID))
        )
        var decision = MenuBarGeometry.followUpDecision(
            openMenus: openMenus,
            previousWindowIDs: previousWindowIDs,
            remainingWaitAttempts: remainingAttempts
        )
        if decision == .openNow,
           remainingAttempts > 0,
           MenuBarGeometry.isAnyWindowVisibleOrFading(
               windowIDs: previousWindowIDs,
               in: windowList,
               minimumAlpha: Config.fadeWaitMinimumAlpha,
               popupMenuLayer: popupLayer,
               popupMinimumAlpha: 0.25
           ) {
            decision = .waitForPreviousMenuToClose
        }

        switch decision {
        case .openNow:
            cancelFollowUpClick()
            logger.debug("Follow-up opening click after previous menu closed.")
            let triggeredItem = currentItem ?? targetItem
            if triggeredItem?.ownerPID == ProcessInfo.processInfo.processIdentifier {
                handleOwnStatusItemHover(
                    location: currentLoc,
                    item: triggeredItem,
                    openMenuWindowIDs: [],
                    screens: screens,
                    generation: generation
                )
                return
            }
            simulateClick(at: currentLoc, screens: screens)
            if isInRight {
                isRightBarScrubActive = true
            }
            lastTriggerLocation = currentLoc
            lastTriggeredItem = triggeredItem
            let targetIsClock = isClockTarget(triggeredItem, cgPoint: cgPoint, screen: screen, screens: screens)
            if targetIsClock {
                clockToggleCooldownUntil = ProcessInfo.processInfo.systemUptime + Config.clockToggleCooldown
            }
            schedulePostClickVerify(
                expectedLocation: currentLoc,
                expectedItem: triggeredItem,
                allowRecoveryRetry: !targetIsClock,
                generation: generation
            )

        case .waitForPreviousMenuToClose:
            logger.debug("Follow-up waiting for previous menu to close (remaining=\(remainingAttempts, privacy: .public)).")
            scheduleFollowUpOpenCheck(
                at: originLocation,
                targetItem: targetItem,
                previousWindowIDs: previousWindowIDs,
                remainingAttempts: remainingAttempts - 1,
                generation: generation
            )

        case .abort:
            cancelFollowUpClick()
            if openMenus.isEmpty,
               !isClockItem(targetItem, screenWidth: screen.frame.width),
               lastTriggerLocation == originLocation {
                clearLastTrigger()
            }
        }
    }

    private func handleOwnStatusItemHover(
        location: CGPoint,
        item: MenuBarStatusItem?,
        openMenuWindowIDs: Set<CGWindowID>,
        screens: [ScreenMetrics],
        generation: UInt64
    ) {
        if !openMenuWindowIDs.isEmpty {
            // Dismiss the previously open third-party/system menu first, then expand or open menu.
            simulateClick(at: location, screens: screens)
            lastTriggerLocation = location
            lastTriggeredItem = item
            isRightBarScrubActive = true
            scheduleFollowUpOpenCheck(
                at: location,
                targetItem: item,
                previousWindowIDs: openMenuWindowIDs,
                remainingAttempts: Config.maxSwitchWaitAttempts,
                generation: generation
            )
            return
        }

        lastTriggerLocation = location
        lastTriggeredItem = item
        isRightBarScrubActive = true

        if isGroupCollapsed {
            setGroupedItemsCollapsed(false, viaHover: true)
            return
        }

        if MenuBarGeometry.shouldSuppressOwnMenuOnHover(
            isGroupCollapsed: isGroupCollapsed,
            suppressOwnMenuUntilLeaving: suppressOwnMenuUntilLeavingMainItem
        ) {
            return
        }

        openOwnMenu()
    }

    private func isClockItem(_ item: MenuBarStatusItem?, screenWidth: CGFloat) -> Bool {
        item.map { MenuBarGeometry.isClockStatusItem($0, screenWidth: screenWidth) } ?? false
    }

    private func isClockTarget(
        _ item: MenuBarStatusItem?,
        cgPoint: CGPoint,
        screen: ScreenMetrics,
        screens: [ScreenMetrics]
    ) -> Bool {
        if let item {
            return MenuBarGeometry.isClockStatusItem(item, screenWidth: screen.frame.width)
        }
        guard let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens) else {
            return false
        }
        let screenFrameCG = CGRect(
            x: screen.frame.minX,
            y: primaryHeight - screen.frame.maxY,
            width: screen.frame.width,
            height: screen.frame.height
        )
        return MenuBarGeometry.isPointInClockRegion(
            cgPoint: cgPoint,
            screenFrameCG: screenFrameCG,
            clockRegionWidth: Config.clockFallbackRegionWidth
        )
    }

    private func schedulePostClickVerify(
        expectedLocation: CGPoint,
        expectedItem: MenuBarStatusItem?,
        allowRecoveryRetry: Bool,
        generation: UInt64
    ) {
        cancelPostClickVerify()
        let timer = Timer(timeInterval: Config.postClickVerifyDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.postClickVerifyTimer = nil

            guard generation == self.interactionGeneration,
                  self.isHoverEnabled,
                  NSEvent.pressedMouseButtons == 0,
                  self.lastTriggeredItem == expectedItem,
                  self.lastTriggerLocation == expectedLocation else {
                return
            }

            let currentLoc = NSEvent.mouseLocation
            let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
            guard let screen = self.effectiveScreenMetrics(containing: currentLoc, screens: screens),
                  MenuBarGeometry.isPointInMenuBar(currentLoc, screen: screen) else {
                return
            }

            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            let windowList = (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]) ?? []
            let openMenus = MenuBarGeometry.openMenuAndPopoverWindows(
                in: windowList,
                popupMenuLayer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
                statusLayer: Int(CGWindowLevelForKey(.statusWindow)),
                menuBarHeight: screen.menuBarHeight,
                screenWidth: screen.frame.width,
                rightAreaMinX: screen.auxiliaryTopRightArea?.minX,
                notchGapHorizontalRange: screen.notchGapHorizontalRange,
                statusItemOwnerPIDs: Set(self.cachedStatusItems.map(\.ownerPID)),
                popoverMinimumAlpha: 0.15
            )
            guard openMenus.isEmpty else {
                return
            }

            let isInRight = MenuBarGeometry.isPointInRightMenuBar(currentLoc, screen: screen)
            let cgPoint = self.cgPointFromAppKit(currentLoc, screens: screens)
            if isInRight {
                self.refreshStatusItemsSynchronouslyIfNeeded(maxAge: 0.6)
            }
            let currentItem = isInRight ? self.rightStatusItem(at: cgPoint, allowRefresh: false) : nil
            let effectiveItem = currentItem ?? expectedItem
            let targetIsClock = self.isClockTarget(effectiveItem, cgPoint: cgPoint, screen: screen, screens: screens)

            // If clicking a non-Apple status item activated its app (e.g. a system monitor popover),
            // treat the switch as succeeded so it doesn't loop open and closed.
            if let effectiveItem,
               !effectiveItem.isAppleItem,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == effectiveItem.ownerPID {
                return
            }

            // Never toggle Clock a second time if Notification Center is already sliding into view.
            if targetIsClock,
               MenuBarGeometry.hasVisibleNotificationCenterWindow(
                   in: windowList,
                   screenWidth: screen.frame.width
               ) {
                return
            }

            let stillSameTarget: Bool
            if let expectedItem, let currentItem {
                stillSameTarget = (expectedItem == currentItem)
            } else if expectedItem == nil && currentItem == nil {
                stillSameTarget = MenuBarGeometry.isWithinRadius(
                    currentLoc,
                    expectedLocation,
                    radius: Config.unmappedFollowUpCancelDistance
                )
            } else {
                stillSameTarget = false
            }

            if allowRecoveryRetry, stillSameTarget {
                self.logger.debug("Retrying hover click after previous menu teardown swallowed follow-up.")
                self.simulateClick(at: currentLoc, screens: screens)
                self.lastTriggerLocation = currentLoc
                self.lastTriggeredItem = effectiveItem
                if targetIsClock {
                    self.clockToggleCooldownUntil = ProcessInfo.processInfo.systemUptime + Config.clockToggleCooldown
                }
            } else if expectedItem == nil && !targetIsClock {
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
            notchGapHorizontalRange: screen.notchGapHorizontalRange,
            statusItemOwnerPIDs: Set(cachedStatusItems.map(\.ownerPID))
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

        if let stationaryOrigin = suppressStationaryRetriggerOrigin,
           MenuBarGeometry.isWithinRadius(mouseLoc, stationaryOrigin, radius: Config.stationaryShiftGuardRadius) {
            return nil
        }

        let isInRight = MenuBarGeometry.isPointInRightMenuBar(mouseLoc, screen: screen)
        if isGroupCollapsed,
           isInRight,
           let mainItem = ownMenuBarStatusItem(),
           MenuBarGeometry.isPointInCollapsedSpacerArea(
               cgPoint: cgPoint,
               mainItemRect: mainItem.rect,
               isGroupCollapsed: isGroupCollapsed
           ) {
            return nil
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        if currentItem?.ownerPID == currentPID,
           !isGroupCollapsed,
           MenuBarGeometry.shouldSuppressOwnMenuOnHover(
               isGroupCollapsed: isGroupCollapsed,
               suppressOwnMenuUntilLeaving: suppressOwnMenuUntilLeavingMainItem
           ) {
            return nil
        }

        if isClockTarget(currentItem, cgPoint: cgPoint, screen: screen, screens: screens),
           ProcessInfo.processInfo.systemUptime < clockToggleCooldownUntil {
            return nil
        }
        if isInRight,
           let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens) {
            let screenFrameCG = CGRect(
                x: screen.frame.minX,
                y: primaryHeight - screen.frame.maxY,
                width: screen.frame.width,
                height: screen.frame.height
            )
            if MenuBarGeometry.isPointInTopRightHotCorner(
                cgPoint: cgPoint,
                screenFrameCG: screenFrameCG,
                cornerSize: Config.hotCornerExclusionSize
            ) {
                return nil
            }
        }

        if currentItem == nil,
           isInRight,
           isStatusItemsCacheFresh(maxAge: Config.statusItemCacheTTL),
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
            notchGapHorizontalRange: screen.notchGapHorizontalRange,
            statusItemOwnerPIDs: Set(cachedStatusItems.map(\.ownerPID))
        )
        let openMenuIDs = Set(openMenus.map(\.windowID))
        if openMenuIDs != lastObservedOpenMenuWindowIDs {
            lastObservedOpenMenuWindowIDs = openMenuIDs
            refreshStatusItemsIfNeeded(force: true)
        }

        if !openMenus.isEmpty {
            let isInRight = MenuBarGeometry.isPointInRightMenuBar(mouseLoc, screen: screen)
            let isOverAppleRight = isInRight && (currentItem?.isAppleItem ?? false)
            let isOverClock = isInRight && isClockTarget(currentItem, cgPoint: cgPoint, screen: screen, screens: screens)
            if MenuBarGeometry.shouldSkipClickForOpenMenus(
                openMenus: openMenus,
                isInRightMenuBar: isInRight,
                isCursorOverAppleRightItem: isOverAppleRight,
                isCursorOverClockItem: isOverClock,
                rightAreaMinX: screen.auxiliaryTopRightArea?.minX,
                screenWidth: screen.frame.width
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
            screenWidth: screen.frame.width,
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

    private func effectiveScreenMetrics(containing point: CGPoint, screens: [ScreenMetrics]) -> ScreenMetrics? {
        guard let screen = MenuBarGeometry.screenContaining(point: point, screens: screens) else {
            return nil
        }
        if screen.menuBarHeight > 0 || point.y < screen.frame.maxY - 60 {
            return screen
        }

        // In macOS Full Screen mode, an auto-revealed menu bar appears as a Window Server strip
        // even before NSScreen.visibleFrame updates.
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]],
              let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens) else {
            return screen
        }

        let cgScreenTopY = primaryHeight - screen.frame.maxY
        let layerKey = kCGWindowLayer as String
        let boundsKey = kCGWindowBounds as String
        let ownerKey = kCGWindowOwnerName as String
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

        for info in windowList {
            guard let owner = info[ownerKey] as? String,
                  owner == "Window Server",
                  let layer = info[layerKey] as? Int,
                  layer >= statusLayer - 2,
                  layer <= statusLayer,
                  let boundsDict = info[boundsKey] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.height >= 20,
                  rect.height <= 60,
                  rect.width >= screen.frame.width * 0.5,
                  abs(rect.minY - cgScreenTopY) <= 4,
                  abs(rect.minX - screen.frame.minX) <= 4 else {
                continue
            }
            let adjustedVisible = CGRect(
                x: screen.visibleFrame.minX,
                y: screen.visibleFrame.minY,
                width: screen.visibleFrame.width,
                height: max(0, (screen.frame.maxY - rect.height) - screen.visibleFrame.minY)
            )
            return ScreenMetrics(
                frame: screen.frame,
                visibleFrame: adjustedVisible,
                auxiliaryTopLeftArea: screen.auxiliaryTopLeftArea,
                auxiliaryTopRightArea: screen.auxiliaryTopRightArea
            )
        }
        return screen
    }

    private func cgPointFromAppKit(_ nsLoc: CGPoint, screens: [ScreenMetrics]) -> CGPoint {
        let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens)
            ?? CGDisplayBounds(CGMainDisplayID()).height
        return MenuBarGeometry.cgPoint(fromAppKit: nsLoc, primaryScreenHeight: primaryHeight)
    }

    private func invalidateStatusItemsCache() {
        cachedStatusItemsTimestamp = 0
    }

    private func isStatusItemsCacheFresh(maxAge: TimeInterval) -> Bool {
        cachedStatusItemsTimestamp > 0 &&
            (ProcessInfo.processInfo.systemUptime - cachedStatusItemsTimestamp) <= maxAge
    }

    private func ownMenuBarStatusItem() -> MenuBarStatusItem? {
        guard let window = statusItem?.button?.window else {
            return nil
        }
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        guard let primaryHeight = MenuBarGeometry.primaryScreenHeight(from: screens) else {
            return nil
        }
        let nsFrame = window.frame
        let cgRect = CGRect(
            x: nsFrame.minX,
            y: primaryHeight - nsFrame.maxY,
            width: nsFrame.width,
            height: nsFrame.height
        )
        return MenuBarStatusItem(
            rect: cgRect,
            isAppleItem: false,
            ownerPID: ProcessInfo.processInfo.processIdentifier
        )
    }

    private func applyRefreshedStatusItems(_ items: [MenuBarStatusItem]) {
        var combined = items
        if let ownItem = ownMenuBarStatusItem(),
           !combined.contains(where: { $0.ownerPID == ownItem.ownerPID }) {
            combined.append(ownItem)
        }
        cachedStatusItems = combined
        cachedStatusItemsTimestamp = ProcessInfo.processInfo.systemUptime
        isRefreshingStatusItems = false
        if let prevItem = lastTriggeredItem, !combined.contains(prevItem) {
            if let resizedSameItem = combined.first(where: {
                $0.ownerPID == prevItem.ownerPID &&
                abs($0.rect.midX - prevItem.rect.midX) < 12 &&
                abs($0.rect.minY - prevItem.rect.minY) < 8
            }) {
                lastTriggeredItem = resizedSameItem
            } else {
                if followUpTimer == nil {
                    let currentLoc = NSEvent.mouseLocation
                    if let lastLoc = lastTriggerLocation,
                       MenuBarGeometry.isWithinRadius(currentLoc, lastLoc, radius: Config.retriggerDistance) {
                        suppressStationaryRetriggerOrigin = currentLoc
                    }
                }
                lastTriggeredItem = nil
            }
        }
    }

    private func rightStatusItem(at cgPoint: CGPoint, allowRefresh: Bool) -> MenuBarStatusItem? {
        if allowRefresh {
            refreshStatusItemsIfNeeded(force: false)
        }
        return MenuBarGeometry.statusItem(
            at: cgPoint,
            in: cachedStatusItems,
            allowVerticalMenuBarTolerance: true
        )
    }

    private func refreshStatusItemsIfNeeded(force: Bool) {
        let ttl = force ? 0.05 : Config.statusItemCacheTTL
        guard !isRefreshingStatusItems, !isStatusItemsCacheFresh(maxAge: ttl) else {
            return
        }
        isRefreshingStatusItems = true
        let currentPID = ProcessInfo.processInfo.processIdentifier
        statusItemQueryQueue.async { [weak self] in
            let items = Self.queryRightSideStatusItems(excludingPID: currentPID)
            DispatchQueue.main.async {
                guard let self else { return }
                self.applyRefreshedStatusItems(items)
            }
        }
    }

    private func refreshStatusItemsSynchronouslyIfNeeded(maxAge: TimeInterval) {
        guard !isStatusItemsCacheFresh(maxAge: maxAge) else {
            return
        }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let items = statusItemQueryQueue.sync {
            Self.queryRightSideStatusItems(excludingPID: currentPID)
        }
        applyRefreshedStatusItems(items)
    }

    private static func queryRightSideStatusItems(excludingPID currentPID: pid_t) -> [MenuBarStatusItem] {
        var items: [MenuBarStatusItem] = []

        let appleBundleIDs = [
            "com.apple.MenuBarAgent",
            "com.apple.controlcenter",
            "com.apple.systemuiserver"
        ]
        let agentPIDs = Set(
            appleBundleIDs.flatMap { bundleID in
                NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .map(\.processIdentifier)
            }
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
        AXUIElementSetMessagingTimeout(appAX, 0.05)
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
        refreshStatusItemsIfNeeded(force: true)
        logger.debug("Click posted at (\(cgLoc.x, privacy: .public), \(cgLoc.y, privacy: .public)).")
    }
}
