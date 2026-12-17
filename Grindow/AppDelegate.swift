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
    #if DEBUG
    private var debugForcedDisplayID: String?
    #endif
    /// Pre-computed per-display plans for 1:1 live horizontal dragging so the
    /// event tap never does WindowServer IPC or SwiftUI refreshes on drag start.
    private var cachedHorizontalPlans: [String: InteractiveHorizontalPlan] = [:]
    /// Pre-computed per-display plans for 1:1 ScreenCaptureKit vertical, non-adjacent,
    /// and edge rubber-band drags.
    private var cachedOverlayPlans: [String: [SwipeDirection: InteractiveOverlayPlan]] = [:]
    /// Reconciles pending interactive horizontal commits if macOS never fires activeSpaceDidChange.
    private var horizontalVerifyTask: Task<Void, Never>?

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
        swipeOverlay.ensurePanelCreated()
        SpaceTransitionAnimator.shared.onPresented = { [weak self] in
            self?.swipeOverlay.bringToFrontIfVisible()
        }
        spaceManager.onActiveSpaceDidChangeSignal = {
            SpaceTransitionAnimator.shared.notifyActiveSpaceChanged()
        }
        SpaceTransitionAnimator.shared.warmCaptureCache()
        swipeLog.log("permissions at launch: ax=\(AccessibilityHelper.shared.isAccessibilityGranted) screenRecording=\(SpaceTransitionAnimator.shared.isScreenRecordingGranted) speed=\(self.settings.transitionSpeed.rawValue, privacy: .public)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        swipeOverlay.hide()
        spaceManager.cancelSwitching()
        strafe_destroy_overlay_space()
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
            spaceManager.refreshSpaces()
            if spaceManager.selectCursorDisplay() == nil, let screen = button.window?.screen {
                spaceManager.selectDisplay(for: screen)
            }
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
            guard let self, self.settings.isEnabled else { return }
            if let display = self.spaceManager.displays.first(where: { $0.id == changedDisplayID }) {
                SpaceTransitionAnimator.shared.rememberLanding(displayID: changedDisplayID, spaceID: display.currentSpaceID)
            }
            guard self.settings.showSwipeGrid,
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
        SpaceTransitionAnimator.shared.retainPreviews(in: spaceManager.displays)
        let ids = spaceManager.spaces.map(\.id)
        let layout = settings.layout(for: spaceManager.selectedDisplayID, liveIDs: ids)
        spaceGrid.arrange(spaceIDs: layout, rows: settings.gridRows, columns: settings.gridColumns)
        spaceGrid.updateCurrentPosition(forSpaceID: spaceManager.navigationSpaceID)
        swipeOverlay.update(grid: spaceGrid, manager: spaceManager)
        rebuildHorizontalPlanCache()
    }

    private func rebuildHorizontalPlanCache() {
        var plans: [String: InteractiveHorizontalPlan] = [:]
        var overlayPlans: [String: [SwipeDirection: InteractiveOverlayPlan]] = [:]
        let scratchGrid = SpaceGrid()
        for display in spaceManager.displays {
            let ids = display.spaces.map(\.id)
            let layout = settings.layout(for: display.id, liveIDs: ids)
            scratchGrid.arrange(spaceIDs: layout, rows: settings.gridRows, columns: settings.gridColumns)
            let effectiveSpaceID = spaceManager.effectiveCurrentSpaceID(for: display)
            guard let currentPos = scratchGrid.position(forSpaceID: effectiveSpaceID),
                  let currentStripIndex = display.spaces.firstIndex(where: { $0.id == effectiveSpaceID }),
                  let center = spaceManager.displayCenterPoint(forDisplayUUID: display.id) else {
                continue
            }

            func adjacentID(in dir: SwipeDirection, expectedDelta: Int) -> UInt64? {
                guard let pos = scratchGrid.targetPosition(from: currentPos, direction: dir, edgeBehavior: settings.edgeBehavior),
                      let id = scratchGrid.spaceID(at: pos),
                      let idx = display.spaces.firstIndex(where: { $0.id == id }),
                      idx == currentStripIndex + expectedDelta else {
                    return nil
                }
                return id
            }

            let leftID = adjacentID(in: .left, expectedDelta: -1)
            let rightID = adjacentID(in: .right, expectedDelta: 1)
            if leftID != nil || rightID != nil {
                plans[display.id] = InteractiveHorizontalPlan(
                    displayID: display.id,
                    leftTargetSpaceID: leftID,
                    rightTargetSpaceID: rightID,
                    pointX: Double(center.x),
                    pointY: Double(center.y)
                )
            }

            var perDir: [SwipeDirection: InteractiveOverlayPlan] = [:]
            for dir in [SwipeDirection.up, .down, .left, .right] {
                // Adjacent horizontal drags use native WindowServer 1:1 Dock swipes instead.
                if dir == .left && leftID != nil { continue }
                if dir == .right && rightID != nil { continue }

                if let targetPos = scratchGrid.targetPosition(from: currentPos, direction: dir, edgeBehavior: settings.edgeBehavior),
                   let targetID = scratchGrid.spaceID(at: targetPos),
                   let targetIdx = display.spaces.firstIndex(where: { $0.id == targetID }) {
                    perDir[dir] = InteractiveOverlayPlan(
                        displayID: display.id,
                        originSpaceID: effectiveSpaceID,
                        direction: dir,
                        targetSpaceID: targetID,
                        stripDelta: targetIdx - currentStripIndex,
                        pointX: Double(center.x),
                        pointY: Double(center.y),
                        followsPendingSwitch: effectiveSpaceID != display.currentSpaceID,
                        targetLabel: settings.customName(forSpaceID: targetID) ?? display.spaces[targetIdx].label
                    )
                } else {
                    // Grid edge: rubber-band only (targetSpaceID == nil).
                    perDir[dir] = InteractiveOverlayPlan(
                        displayID: display.id,
                        originSpaceID: effectiveSpaceID,
                        direction: dir,
                        targetSpaceID: nil,
                        stripDelta: 0,
                        pointX: Double(center.x),
                        pointY: Double(center.y)
                    )
                }
            }
            overlayPlans[display.id] = perDir
        }
        cachedHorizontalPlans = plans
        cachedOverlayPlans = overlayPlans
    }

    // MARK: - Gesture Interceptor

    private func setupGestureInterceptor() {
        gestureInterceptor.onSwipe = { [weak self] direction, nativeDockPassedThrough in
            self?.handleSwipe(direction: direction, nativeDockPassedThrough: nativeDockPassedThrough)
        }

        gestureInterceptor.onGestureBegan = { [weak self] in
            guard let self else { return }
            let displayID: String
            #if DEBUG
            if let forced = self.debugForcedDisplayID {
                displayID = forced
                self.activeSwipeDisplayID = forced
                self.spaceManager.selectDisplay(forced)
            } else {
                displayID = self.spaceManager.selectCursorDisplay() ?? self.spaceManager.selectedDisplayID
                self.activeSwipeDisplayID = displayID
            }
            #else
            displayID = self.spaceManager.selectCursorDisplay() ?? self.spaceManager.selectedDisplayID
            self.activeSwipeDisplayID = displayID
            #endif

            // Tear down any finished commit slide or cancel bounce-back right away so
            // speculative prefetch can start immediately on touch-down.
            SpaceTransitionAnimator.shared.finishCommitSlideImmediatelyIfNeeded()

            // Speculatively prefetch a fresh snapshot of the current Space while fingers are
            // still landing (before motion locks) so 1:1 vertical/jump/edge drags start at ~0ms.
            if self.settings.isEnabled,
               self.settings.transitionSpeed != .instant,
               SpaceTransitionAnimator.shared.isScreenRecordingGranted,
               !SpaceTransitionAnimator.shared.isOverlayActive,
               let display = self.spaceManager.displays.first(where: { $0.id == displayID }),
               let (screen, number) = self.spaceManager.screenAndDisplayNumber(forDisplayUUID: displayID) {
                let currentSpaceID = self.spaceManager.effectiveCurrentSpaceID(for: display)
                // Never save a half-completed native slide as the next Space.
                if currentSpaceID == display.currentSpaceID {
                    SpaceTransitionAnimator.shared.prefetchSnapshot(
                        displayID: displayID,
                        spaceID: currentSpaceID,
                        screen: screen,
                        displayNumber: number
                    )
                }
            }
        }

        gestureInterceptor.onSwipeMotionDetected = { [weak self] in
            guard let self, self.settings.isEnabled, self.settings.showSwipeGrid else { return }
            if let displayID = self.activeSwipeDisplayID ?? self.spaceManager.selectCursorDisplay() {
                self.spaceManager.selectDisplay(displayID)
            }
            self.swipeOverlay.showHeld(grid: self.spaceGrid, manager: self.spaceManager)
        }

        gestureInterceptor.onSwipeMotionEnded = { [weak self] in
            guard let self, self.settings.showSwipeGrid else { return }
            self.swipeOverlay.scheduleDismiss()
        }

        gestureInterceptor.onQueryInteractiveHorizontal = { [weak self] direction in
            self?.interactiveHorizontalPlan(for: direction) ?? .unavailable
        }

        gestureInterceptor.onInteractiveHorizontalPreview = { [weak self] previewSpaceID in
            guard let self, self.settings.showSwipeGrid else { return }
            let id = previewSpaceID ?? self.spaceManager.navigationSpaceID
            self.swipeOverlay.updateHighlight(spaceID: id)
        }

        gestureInterceptor.onInteractiveHorizontalBegan = {
            SpaceTransitionAnimator.shared.finishCommitSlideImmediatelyIfNeeded()
        }

        gestureInterceptor.onInteractiveHorizontalFinished = { [weak self] outcome in
            self?.handleInteractiveHorizontalFinished(outcome)
        }

        gestureInterceptor.onQueryInteractiveOverlay = { [weak self] direction in
            self?.interactiveOverlayPlan(for: direction) ?? .unavailable
        }

        gestureInterceptor.onInteractiveOverlayBegan = { [weak self] plan, initialProgress in
            guard let self,
                  let (screen, number) = self.spaceManager.screenAndDisplayNumber(forDisplayUUID: plan.displayID) else {
                return
            }
            SpaceTransitionAnimator.shared.beginInteractive(
                plan: plan,
                screen: screen,
                displayNumber: number,
                initialProgress: initialProgress,
                isSpaceCurrent: { [weak self] displayID, spaceID in
                    self?.spaceManager.isLiveCurrentSpace(spaceID, onDisplay: displayID) ?? false
                },
                liveStripDelta: { [weak self] displayID, targetSpaceID in
                    self?.spaceManager.liveStripDelta(onDisplay: displayID, to: targetSpaceID)
                },
                onTargetLanded: { [weak self] displayID, targetSpaceID in
                    self?.spaceManager.protectEmptyDesktopIfNeeded(displayID: displayID, targetSpaceID: targetSpaceID)
                }
            )
        }

        gestureInterceptor.onInteractiveOverlayChanged = { progress in
            SpaceTransitionAnimator.shared.updateInteractive(progress: progress)
        }

        gestureInterceptor.onInteractiveOverlayFinished = { [weak self] plan, _, velocity, committed in
            self?.handleInteractiveOverlayFinished(plan: plan, velocity: velocity, committed: committed)
        }

        #if DEBUG
        gestureInterceptor.onDebugSelectDisplay = { [weak self] displayID in
            guard let self else { return }
            self.debugForcedDisplayID = displayID.isEmpty ? nil : displayID
            if !displayID.isEmpty {
                self.activeSwipeDisplayID = displayID
                self.spaceManager.selectDisplay(displayID)
                self.rebuildGrid()
            }
        }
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
                    SpaceTransitionAnimator.shared.invalidateCaptureCache()
                    self.swipeOverlay.hide()
                }
            }
            .store(in: &cancellables)

        let workspace = NSWorkspace.shared.notificationCenter
        let locked = DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))
        workspace.publisher(for: NSWorkspace.screensDidSleepNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification), locked)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.spaceManager.cancelSwitching()
                self?.swipeOverlay.hide()
                SpaceTransitionAnimator.shared.invalidateCaptureCache()
            }
            .store(in: &cancellables)

        permissions.$isScreenRecordingGranted.combineLatest(settings.$transitionSpeed, permissions.$isGranted, settings.$isEnabled)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] granted, speed, accessible, enabled in
                guard let self else { return }
                if granted, speed != .instant, accessible, enabled {
                    // Seed the current Space before a fast native swipe can leave it.
                    SpaceTransitionAnimator.shared.rememberLanding(
                        displayID: self.spaceManager.selectedDisplayID, spaceID: self.spaceManager.activeSpaceID
                    )
                    return
                }
                if SpaceTransitionAnimator.shared.isOverlayActive {
                    self.spaceManager.cancelSwitching()
                    self.swipeOverlay.hide()
                }
                SpaceTransitionAnimator.shared.invalidateCaptureCache()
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

    /// Returns the pre-computed live 1:1 horizontal drag plan in O(1) without
    /// WindowServer or cfprefsd IPCs inside the event tap callback.
    private func interactiveHorizontalPlan(for direction: SwipeDirection) -> DragPlanQuery<InteractiveHorizontalPlan> {
        guard direction == .left || direction == .right,
              settings.isEnabled,
              settings.transitionSpeed != .instant,
              AccessibilityHelper.shared.isGranted else {
            return .unavailable
        }

        let nativeStatus = NativeTrackpadGestures.cachedStatus()
        guard !nativeStatus.threeFingerDrag, !nativeStatus.claimsHorizontalPageSwipe else {
            return .unavailable
        }

        if spaceManager.isSwitching || SpaceTransitionAnimator.shared.isBlockingNewGesture {
            return .busy
        }

        let displayID = activeSwipeDisplayID ?? spaceManager.cursorDisplayID() ?? spaceManager.selectedDisplayID
        guard let plan = cachedHorizontalPlans[displayID] else { return .unavailable }
        guard (direction == .left && plan.leftTargetSpaceID != nil)
            || (direction == .right && plan.rightTargetSpaceID != nil) else {
            return .unavailable
        }

        guard !spaceManager.isExposeActiveCached() else {
            return .unavailable
        }

        // Do this synchronously before the first Dock frame can be posted.
        SpaceTransitionAnimator.shared.discardPrefetch()
        return .ready(plan)
    }

    private func handleInteractiveHorizontalFinished(_ outcome: InteractiveHorizontalOutcome) {
        activeSwipeDisplayID = nil
        guard outcome.committed, let targetID = outcome.targetSpaceID else {
            if settings.showSwipeGrid {
                swipeOverlay.updateHighlight(spaceID: spaceManager.navigationSpaceID)
                swipeOverlay.scheduleDismiss()
            }
            return
        }
        spaceManager.selectDisplay(outcome.displayID)
        spaceManager.recordInteractiveCommit(displayID: outcome.displayID, targetSpaceID: targetID)
        SpaceTransitionAnimator.shared.rememberLanding(displayID: outcome.displayID, spaceID: targetID, delayMilliseconds: 380)
        // Rebuild plans IMMEDIATELY using the expected destination Space so a rapid
        // follow-up swipe never reuses the previous Space's horizontal/overlay plan.
        rebuildGrid()
        swipeLog.log("interactive horizontal drag committed -> space \(targetID)")
        if settings.showSwipeGrid {
            spaceGrid.updateCurrentPosition(forSpaceID: targetID)
            swipeOverlay.show(grid: spaceGrid, manager: spaceManager, highlightedSpaceID: targetID)
        }

        // A full-screen horizontal transition can take ~1s to publish its
        // destination. Don't reset the selection in the middle of that slide.
        let displayID = outcome.displayID
        horizontalVerifyTask?.cancel()
        horizontalVerifyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, let self else { return }
            if self.spaceManager.hasPendingInteractiveTarget(targetID, onDisplay: displayID) {
                self.spaceManager.clearPendingInteractiveTarget(for: displayID)
                self.syncGridToSystem()
            }
        }
    }

    private func interactiveOverlayPlan(for direction: SwipeDirection) -> DragPlanQuery<InteractiveOverlayPlan> {
        // Decline before the drag suppresses normal discrete navigation.
        guard #available(macOS 14.0, *),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              settings.isEnabled,
              settings.transitionSpeed != .instant,
              AccessibilityHelper.shared.isGranted,
              AccessibilityHelper.shared.isScreenRecordingGranted else {
            return .unavailable
        }

        let nativeStatus = NativeTrackpadGestures.cachedStatus()
        guard !nativeStatus.threeFingerDrag else { return .unavailable }
        if (direction == .left || direction == .right) && nativeStatus.claimsHorizontalPageSwipe {
            return .unavailable
        }

        if spaceManager.isSwitching || SpaceTransitionAnimator.shared.isBlockingNewGesture {
            return .busy
        }

        let displayID = activeSwipeDisplayID ?? spaceManager.cursorDisplayID() ?? spaceManager.selectedDisplayID
        guard let plan = cachedOverlayPlans[displayID]?[direction] else { return .unavailable }
        if plan.targetSpaceID == nil && settings.edgeBounceDistance == 0 { return .unavailable }
        guard !spaceManager.isExposeActiveCached() else { return .unavailable }
        return .ready(plan)
    }

    private func handleInteractiveOverlayFinished(plan: InteractiveOverlayPlan, velocity: Double, committed: Bool) {
        activeSwipeDisplayID = nil
        // Immediately advance the HUD highlight and cached plans on commit so there is
        // zero visual lag during the slide-out animation and rapid next swipes
        // route from the destination Space.
        if committed, let targetID = plan.targetSpaceID {
            horizontalVerifyTask?.cancel()
            spaceManager.selectDisplay(plan.displayID)
            spaceManager.recordInteractiveCommit(displayID: plan.displayID, targetSpaceID: targetID)
            rebuildGrid()
            if settings.showSwipeGrid {
                spaceGrid.updateCurrentPosition(forSpaceID: targetID)
                swipeOverlay.show(grid: spaceGrid, manager: spaceManager, highlightedSpaceID: targetID)
            }
        }

        SpaceTransitionAnimator.shared.finishInteractive(
            committed: committed,
            velocity: velocity,
            speed: settings.transitionSpeed
        ) { [weak self] didCommit in
            guard let self else { return }
            if didCommit, let targetID = plan.targetSpaceID {
                swipeLog.log("interactive overlay drag (\(String(describing: plan.direction), privacy: .public)) committed -> space \(targetID)")
                if !SpaceTransitionAnimator.shared.isOverlayActive {
                    self.spaceManager.selectDisplay(plan.displayID)
                    self.syncGridToSystem()
                    // macOS already finished switching underneath during the slide-out,
                    // so a short 80ms settle capture populates prefetch for the next swipe.
                    SpaceTransitionAnimator.shared.rememberLanding(displayID: plan.displayID, spaceID: targetID, delayMilliseconds: 80)
                }
            } else {
                self.spaceManager.selectDisplay(plan.displayID)
                // A pullback or edge bounce never registered a destination.
                // It may overlap a native slide whose target is still pending.
                if committed, let targetID = plan.targetSpaceID,
                   self.spaceManager.hasPendingInteractiveTarget(targetID, onDisplay: plan.displayID) {
                    self.spaceManager.clearPendingInteractiveTarget(for: plan.displayID)
                }
                self.syncGridToSystem()
                if self.settings.showSwipeGrid && !self.gestureInterceptor.isTrackingSwipe {
                    self.swipeOverlay.updateHighlight(spaceID: self.spaceManager.navigationSpaceID)
                    self.swipeOverlay.scheduleDismiss()
                }
            }
        }
    }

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

        let displayName = spaceManager.displays.first(where: { $0.id == spaceManager.selectedDisplayID })?.name ?? spaceManager.selectedDisplayID

        if let targetPosition = target {
            guard let id = spaceGrid.spaceID(at: targetPosition) else { return }
            guard spaceManager.switchToSpace(id: id, direction: direction) else {
                swipeLog.log("\(source, privacy: .public) \(String(describing: direction), privacy: .public) [\(displayName, privacy: .public)]: \(current.row),\(current.column) -> \(targetPosition.row),\(targetPosition.column) refused: \(self.spaceManager.lastError ?? "", privacy: .public)")
                return
            }
            swipeLog.log("\(source, privacy: .public) \(String(describing: direction), privacy: .public) [\(displayName, privacy: .public)]: \(current.row),\(current.column) -> \(targetPosition.row),\(targetPosition.column) (space \(navigationID) -> \(id))")
        } else {
            swipeLog.log("\(source, privacy: .public) \(String(describing: direction), privacy: .public) [\(displayName, privacy: .public)]: \(current.row),\(current.column) at the edge (\(self.settings.edgeBehavior.rawValue, privacy: .public))")
            if settings.edgeBehavior == .bounce && settings.showBounceAnimation && settings.edgeBounceDistance > 0 {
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
        window.setContentSize(NSSize(width: 620, height: 560))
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
