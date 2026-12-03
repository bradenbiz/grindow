import Cocoa
import Combine
import SwiftUI
import os

/// Swipe handling trace, public so `/usr/bin/log show` can read it.
let swipeLog = Logger(subsystem: "com.grindow.app", category: "swipe")

/// The main application delegate that coordinates all Grindow components.
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {

    // MARK: - Components

    private let spaceManager = SpaceManager.shared
    private let gestureInterceptor = GestureInterceptor.shared
    private let hotkeyManager = HotkeyManager.shared
    private let settings = AppSettings.shared
    private let spaceGrid = SpaceGrid()
    private let swipeOverlay = SwipeGridOverlayController()
    private var cancellables = Set<AnyCancellable>()
    /// Display captured when the current 3-finger touch gesture began, so an
    /// external switch on another monitor mid-swipe cannot hijack its target display.
    private var activeSwipeDisplayID: String?

    // MARK: - UI

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var settingsWindow: NSWindow?
    private var gridConfigWindow: NSWindow?
    private var eventMonitor: Any?

    // MARK: - App Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupPopover()
        setupSpaceGrid()
        setupGestureInterceptor()
        setupHotkeys()
        setupEventMonitor()
        showFirstRunGuideIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        swipeOverlay.hide()
        spaceManager.cancelSwitching()
        gestureInterceptor.stop()
        hotkeyManager.unregister()
    }

    // MARK: - Status Item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "square.grid.3x3", accessibilityDescription: "Grindow")
            image?.isTemplate = true
            button.image = image
            button.action = #selector(togglePopover)
            button.target = self
        }
    }

    // MARK: - Popover

    private func setupPopover() {
        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true

        let menuBarView = MenuBarView(
            spaceGrid: spaceGrid,
            spaceManager: spaceManager,
            settings: settings,
            gestureInterceptor: gestureInterceptor,
            onSelectSpace: { [weak self] targetID in
                guard let self else { return }
                self.popover.close()
                if self.spaceManager.switchToSpace(id: targetID),
                   self.settings.showSwipeGrid,
                   self.settings.showGridOnAllSpaceChanges {
                    self.swipeOverlay.show(grid: self.spaceGrid, manager: self.spaceManager)
                }
            },
            onOpenSettings: { [weak self] in
                self?.popover.close()
                self?.openSettingsWindow()
            },
            onOpenGridConfig: { [weak self] in
                self?.popover.close()
                self?.openGridConfigWindow()
            },
            onQuit: {
                NSApplication.shared.terminate(nil)
            }
        )

        let controller = NSHostingController(rootView: menuBarView)
        controller.sizingOptions = [.preferredContentSize]
        popover.contentViewController = controller
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }

        if popover.isShown {
            popover.close()
        } else {
            spaceManager.clearStaleErrorIfResolved()
            syncGridToSystem()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    // MARK: - Click-outside-to-close monitor

    private func setupEventMonitor() {
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            if let popover = self?.popover, popover.isShown {
                popover.close()
            }
        }
    }

    // MARK: - Space Grid

    private func setupSpaceGrid() {
        spaceManager.onChange = { [weak self] in self?.rebuildGrid() }
        spaceManager.onExternalSpaceChange = { [weak self] changedDisplayID in
            guard let self,
                  self.settings.isEnabled,
                  self.settings.showSwipeGrid,
                  self.settings.showGridOnAllSpaceChanges else { return }
            self.spaceManager.selectDisplay(changedDisplayID)
            self.rebuildGrid()
            self.swipeOverlay.show(grid: self.spaceGrid, manager: self.spaceManager)
        }
        rebuildGrid()
        settings.$gridRows.combineLatest(settings.$gridColumns)
            .debounce(for: .milliseconds(30), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.rebuildGrid() }
            .store(in: &cancellables)
    }

    private func syncGridToSystem() {
        spaceManager.refreshSpaces()
        rebuildGrid()
    }

    private func rebuildGrid() {
        let ids = spaceManager.spaces.map(\.id)
        let layout = settings.layout(for: spaceManager.selectedDisplayID, liveIDs: ids)
        spaceGrid.arrange(spaceIDs: layout, rows: settings.gridRows, columns: settings.gridColumns)
        spaceGrid.updateCurrentPosition(forSpaceID: spaceManager.activeSpaceID)
        swipeOverlay.update(grid: spaceGrid, manager: spaceManager)
    }

    // MARK: - Gesture Interceptor

    private func setupGestureInterceptor() {
        gestureInterceptor.onSwipe = { [weak self] direction, nativeDockPassedThrough in
            self?.handleSwipe(direction: direction, nativeDockPassedThrough: nativeDockPassedThrough)
        }

        gestureInterceptor.onGestureBegan = { [weak self] in
            guard let self else { return }
            self.activeSwipeDisplayID = self.spaceManager.selectCursorDisplay() ?? self.spaceManager.selectedDisplayID
        }

        #if DEBUG
        gestureInterceptor.startDebugSwipeInjection()
        #endif

        let permissions = AccessibilityHelper.shared
        permissions.startMonitoring()
        settings.$isEnabled.combineLatest(permissions.$isGranted)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled, granted in
                guard let self else { return }
                if granted {
                    self.spaceManager.clearStaleErrorIfResolved()
                }
                if enabled && granted {
                    self.gestureInterceptor.start()
                } else {
                    self.gestureInterceptor.stop()
                    self.spaceManager.cancelSwitching()
                    self.swipeOverlay.hide()
                }
            }
            .store(in: &cancellables)

        settings.$showSwipeGrid
            .sink { [weak self] show in
                if !show { self?.swipeOverlay.hide() }
            }
            .store(in: &cancellables)
    }

    // MARK: - Global Hotkeys

    private func setupHotkeys() {
        hotkeyManager.onDirection = { [weak self] direction in
            guard let self, self.settings.isEnabled else { return }
            let displayID = self.spaceManager.selectCursorDisplay() ?? self.spaceManager.selectedDisplayID
            self.navigateGrid(direction: direction, source: "hotkey", displayID: displayID)
        }

        let permissions = AccessibilityHelper.shared
        Publishers.CombineLatest4(
            settings.$isEnabled,
            settings.$hotkeysEnabled,
            settings.$hotkeyModifiers,
            permissions.$isGranted
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] enabled, hotkeysEnabled, preset, granted in
            self?.hotkeyManager.apply(enabled: enabled && hotkeysEnabled && granted, preset: preset)
        }
        .store(in: &cancellables)
    }

    // MARK: - Swipe & Grid Navigation

    private func handleSwipe(direction: SwipeDirection, nativeDockPassedThrough: Bool) {
        guard settings.isEnabled else {
            swipeLog.log("swipe \(String(describing: direction), privacy: .public): ignored, Grindow is disabled")
            return
        }

        let nativeStatus = NativeTrackpadGestures.currentStatus()
        if nativeStatus.threeFingerDrag {
            spaceManager.lastError = "Three-Finger Drag is enabled in Accessibility › Pointer Control and conflicts with three-finger swipes."
            swipeLog.log("swipe \(String(describing: direction), privacy: .public): skipped, three-finger drag enabled")
            return
        }

        // If macOS already received the native Dock swipe for THIS gesture,
        // skip so we never switch Spaces twice.
        if nativeDockPassedThrough {
            swipeLog.log("swipe \(String(describing: direction), privacy: .public): skipped, macOS already received native Dock swipe")
            return
        }

        // If the active Dock-control suppression tap is running, it suppresses macOS's
        // native 3-finger horizontal (mode 2) and vertical Dock swipes. Only skip when
        // horizontal is set to mode 1 ("Swipe between pages") or when the suppression
        // tap is unavailable and macOS claims this axis.
        let suppressionHandlesAxis: Bool
        switch direction {
        case .left, .right:
            suppressionHandlesAxis = gestureInterceptor.isDockSuppressionActive && !nativeStatus.claimsHorizontalPageSwipe
        case .up, .down:
            suppressionHandlesAxis = gestureInterceptor.isDockSuppressionActive
        }

        let axisClaimed = (direction == .left || direction == .right)
            ? nativeStatus.claimsHorizontalSwipes
            : nativeStatus.claimsVerticalSwipes

        if axisClaimed && !suppressionHandlesAxis {
            spaceManager.lastError = nativeGestureConflictMessage(for: direction, status: nativeStatus)
            swipeLog.log("swipe \(String(describing: direction), privacy: .public): skipped, macOS also uses three-finger swipes on this axis")
            return
        }

        let targetDisplay = activeSwipeDisplayID
        activeSwipeDisplayID = nil
        navigateGrid(direction: direction, source: "swipe", displayID: targetDisplay)
    }

    private func navigateGrid(direction: SwipeDirection, source: String, displayID: String?) {
        if let displayID {
            spaceManager.selectDisplay(displayID)
        }
        syncGridToSystem()
        // Repeated swipes route from the pending destination without falsely
        // marking it active in the UI before macOS confirms it.
        let navigationID = spaceManager.navigationSpaceID
        guard let current = spaceGrid.position(forSpaceID: navigationID) else {
            swipeLog.log("\(source, privacy: .public) \(String(describing: direction), privacy: .public): Space \(navigationID) is not in the grid")
            return
        }

        let target = spaceGrid.targetPosition(
            from: current,
            direction: direction,
            edgeBehavior: settings.edgeBehavior
        )

        if let targetPosition = target {
            guard let id = spaceGrid.spaceID(at: targetPosition) else { return }
            guard spaceManager.switchToSpace(id: id) else {
                swipeLog.log("\(source, privacy: .public) \(String(describing: direction), privacy: .public): \(current.row),\(current.column) -> \(targetPosition.row),\(targetPosition.column) refused: \(self.spaceManager.lastError ?? "", privacy: .public)")
                return
            }
            swipeLog.log("\(source, privacy: .public) \(String(describing: direction), privacy: .public): \(current.row),\(current.column) -> \(targetPosition.row),\(targetPosition.column)")
        } else {
            swipeLog.log("\(source, privacy: .public) \(String(describing: direction), privacy: .public): \(current.row),\(current.column) at the edge (\(self.settings.edgeBehavior.rawValue, privacy: .public))")
            if settings.edgeBehavior == .bounce && settings.showBounceAnimation {
                let targetScreen = spaceManager.screen(forDisplayUUID: spaceManager.selectedDisplayID)
                BounceOverlayController.shared.showBounce(direction: direction, on: targetScreen)
            }
        }

        if settings.showSwipeGrid {
            swipeOverlay.show(grid: spaceGrid, manager: spaceManager)
        }
    }

    private func nativeGestureConflictMessage(for direction: SwipeDirection, status: NativeTrackpadGestures.Status) -> String {
        switch direction {
        case .left, .right:
            if status.claimsHorizontalPageSwipe {
                return "macOS uses three-finger left/right for \"Swipe between pages\". Change it in Trackpad settings or click Move to 4 Fingers."
            }
            return "macOS also uses three-finger left/right swipes. In Trackpad settings, turn off \"Swipe between full-screen apps\" or move it to four fingers."
        case .up, .down:
            return "macOS also uses three-finger up/down swipes. In Trackpad settings, turn off Mission Control and App Exposé or move them to four fingers."
        }
    }

    // MARK: - First-Run Guide

    private func showFirstRunGuideIfNeeded() {
        guard !settings.hasShownFirstRunGuide else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }

            let alert = NSAlert()
            alert.messageText = "Welcome to Grindow"
            alert.informativeText = """
            Grindow lets you navigate macOS Spaces in a 2D grid with three-finger swipes or keyboard shortcuts (\(self.settings.hotkeyModifiers.shortLabel)).

            For the cleanest experience, move macOS's built-in Space switching, Mission Control, and App Exposé gestures to four fingers so they never compete with Grindow's three-finger swipes. You can restore your original settings anytime in Grindow Settings.

            Make sure Accessibility is enabled for Grindow in Settings.
            """
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Move macOS Gestures to 4 Fingers")
            alert.addButton(withTitle: "Open Trackpad Settings")
            alert.addButton(withTitle: "Later")

            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                NativeTrackpadGestures.Coordinator.shared.moveNativeGesturesToFourFingers()
            } else if response == .alertSecondButtonReturn {
                let urls = [
                    "x-apple.systempreferences:com.apple.Trackpad-Settings.extension",
                    "x-apple.systempreferences:com.apple.preference.trackpad"
                ]
                for raw in urls {
                    if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                        break
                    }
                }
            }

            self.settings.hasShownFirstRunGuide = true
        }
    }

    // MARK: - Windows

    private func openSettingsWindow() {
        if let window = settingsWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let settingsView = SettingsView(settings: settings)
        let hostingController = NSHostingController(rootView: settingsView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "Grindow Settings"
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 520, height: 700))
        window.center()
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        settingsWindow = window
    }

    private func openGridConfigWindow() {
        syncGridToSystem()

        if let window = gridConfigWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let gridView = GridConfigView(
            spaceManager: spaceManager,
            spaceGrid: spaceGrid,
            settings: settings
        )
        let hostingController = NSHostingController(rootView: gridView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "Grid Layout"
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 600, height: 500))
        window.center()
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        gridConfigWindow = window
    }
}

// MARK: - NSWindowDelegate

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === settingsWindow {
            settingsWindow = nil
        } else if window === gridConfigWindow {
            gridConfigWindow = nil
        }
    }
}
