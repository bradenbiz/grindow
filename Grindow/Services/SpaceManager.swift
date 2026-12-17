import Cocoa
import CoreGraphics

@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> UInt32
@_silgen_name("CGSCopyManagedDisplaySpaces")
private func CGSCopyManagedDisplaySpaces(_ connection: UInt32, _ display: CFString?) -> CFArray?

@MainActor
class SpaceManager: ObservableObject {
    static let shared = SpaceManager()
    @Published private(set) var displays: [DisplaySpaces] = []
    @Published private(set) var spaces: [SpaceInfo] = []
    @Published private(set) var activeSpaceID: UInt64 = 0
    @Published private(set) var selectedDisplayID = ""
    @Published private(set) var isSwitching = false
    @Published private(set) var isAddingDesktop = false
    @Published var lastError: String?

    var onChange: (() -> Void)?
    /// Called with the display UUID when macOS switches Spaces outside of a Grindow switch.
    var onExternalSpaceChange: ((String) -> Void)?
    /// Lightweight wake-up signal fired immediately on every `activeSpaceDidChangeNotification`.
    var onActiveSpaceDidChangeSignal: (() -> Void)?

    private var observers: [NSObjectProtocol] = []
    private var pendingRefreshTask: Task<Void, Never>?
    private var cachedMainDisplayUUID: String?
    private var exposeCache: (active: Bool, at: TimeInterval)?
    /// Tracks an in-flight Grindow switch so its own activeSpaceDidChange notification
    /// is not misclassified as an external macOS Space change.
    private var activeSwitchDisplayID: String?
    /// Intended 2D navigation direction for the in-flight switch (used by
    /// `SpaceTransitionAnimator` to slide vertically on row changes or horizontally
    /// on multi-Space jumps).
    private var activeSwitchDirection: SwipeDirection?
    /// Binds the empty-desktop yank guard strictly to an actual Grindow transition.
    private var pendingYankGuard: (displayID: String, targetSpaceID: UInt64, expiresAt: Date)?
    /// Per-display expected destination Space while a just-committed interactive drag
    /// is finishing its animation (before macOS fires activeSpaceDidChange).
    private var pendingInteractiveTargets: [String: (originSpaceID: UInt64, spaceID: UInt64, expiresAt: Date)] = [:]
    /// Per-display last observed active Space IDs for multi-monitor external change detection.
    private var lastObservedSpaceByDisplay: [String: UInt64] = [:]

    private lazy var coordinator: SpaceSwitchCoordinator = {
        let worker = SpaceSwitchCoordinator(snapshot: { [weak self] id in
            self?.readDisplays().first { $0.id == id }
        }, post: { [weak self] right, display, steps in
            guard let self else { throw SpaceSwitchCoordinator.Failure.unavailable }
            try await self.postSwipe(right: right, display: display, steps: steps)
        })
        worker.onProgress = { [weak self] in
            guard let self else { return }
            self.refreshSpaces()
            self.onChange?()
            if SpaceTransitionAnimator.shared.isOverlayActive {
                SpaceTransitionAnimator.shared.animateOut(speed: AppSettings.shared.transitionSpeed)
            }
        }
        worker.onFinish = { [weak self] error in
            guard let self else { return }
            let finishedDisplayID = self.activeSwitchDisplayID
            self.isSwitching = false
            self.activeSwitchDisplayID = nil
            self.activeSwitchDirection = nil
            self.lastError = error?.localizedDescription
            self.refreshSpaces()
            // Update only the completed switch's display baseline so an external
            // switch on another monitor whose notification arrives next isn't masked.
            if let finishedDisplayID,
               let finishedDisplay = self.displays.first(where: { $0.id == finishedDisplayID }) {
                self.lastObservedSpaceByDisplay[finishedDisplayID] = finishedDisplay.currentSpaceID
                if error == nil {
                    let delayMs = SpaceTransitionAnimator.shared.isOverlayActive ? 160 : 350
                    SpaceTransitionAnimator.shared.rememberLanding(
                        displayID: finishedDisplayID,
                        spaceID: finishedDisplay.currentSpaceID,
                        delayMilliseconds: delayMs
                    )
                }
            }
            self.onChange?()
            if let error {
                swipeLog.log("switch finished with error: \(error.localizedDescription, privacy: .public) (display=\(finishedDisplayID ?? "nil", privacy: .public) active=\(self.activeSpaceID))")
                SpaceTransitionAnimator.shared.cancel()
            } else if SpaceTransitionAnimator.shared.isOverlayActive {
                SpaceTransitionAnimator.shared.animateOut(speed: AppSettings.shared.transitionSpeed)
            }
            if error == nil {
                self.guardAgainstEmptyDesktopYankIfMatched()
            } else {
                self.pendingYankGuard = nil
            }
        }
        return worker
    }()

    private init() {
        refreshSpaces()
        recordObservedSpaces()

        let wsCenter = NSWorkspace.shared.notificationCenter
        observers.append(wsCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleActiveSpaceDidChange() }
        })

        // Keep full-screen app spaces and labels live automatically without manual refresh.
        let liveWorkspaceEvents: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification
        ]
        for name in liveWorkspaceEvents {
            observers.append(wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleTopologyRefresh() }
            })
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cachedMainDisplayUUID = nil
                self?.exposeCache = nil
                self?.cancelSwitching()
                self?.refreshSpaces()
                self?.onChange?()
            }
        })
    }

    private func recordObservedSpaces() {
        lastObservedSpaceByDisplay = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0.currentSpaceID) })
    }

    private func handleActiveSpaceDidChange() {
        let previousByDisplay = lastObservedSpaceByDisplay
        refreshSpaces()
        onActiveSpaceDidChangeSignal?()
        let currentByDisplay = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0.currentSpaceID) })
        lastObservedSpaceByDisplay = currentByDisplay

        // Clear any pending interactive target once macOS confirms arrival, it expires,
        // or the display genuinely moved elsewhere outside an active Grindow transition.
        let now = Date()
        let overlayActive = SpaceTransitionAnimator.shared.isOverlayActive
        var interactiveManagedDisplays = Set<String>()
        for (displayID, pending) in pendingInteractiveTargets {
            let current = currentByDisplay[displayID] ?? 0
            let previous = previousByDisplay[displayID] ?? 0
            if now > pending.expiresAt {
                pendingInteractiveTargets.removeValue(forKey: displayID)
            } else if current == pending.spaceID {
                interactiveManagedDisplays.insert(displayID)
                pendingInteractiveTargets.removeValue(forKey: displayID)
            } else if !overlayActive && !isSwitching && previous != 0 && current != previous {
                // During rapid chained horizontal swipes (A -> B -> C), macOS can emit
                // the notification for B while C is already in flight. Treat any Space
                // strictly between origin and target as part of our own chained route.
                let isIntermediate: Bool = {
                    guard let display = displays.first(where: { $0.id == displayID }),
                          let originIdx = display.spaces.firstIndex(where: { $0.id == pending.originSpaceID }),
                          let targetIdx = display.spaces.firstIndex(where: { $0.id == pending.spaceID }),
                          let currentIdx = display.spaces.firstIndex(where: { $0.id == current }) else {
                        return false
                    }
                    let lo = min(originIdx, targetIdx)
                    let hi = max(originIdx, targetIdx)
                    return (lo...hi).contains(currentIdx)
                }()
                if isIntermediate {
                    interactiveManagedDisplays.insert(displayID)
                } else {
                    pendingInteractiveTargets.removeValue(forKey: displayID)
                }
            }
        }

        // While SpaceTransitionAnimator is actively switching/dragging/reverting underneath
        // our frozen snapshot, never let the uncommitted intermediate notification hijack
        // the HUD or overwrite the live plan cache.
        if !SpaceTransitionAnimator.shared.isBlockingNewGesture {
            onChange?()
        }

        // Track switch ownership separately from the yank guard: only filter out
        // notifications belonging to a currently in-flight Grindow switch or the
        // exact Space that just landed.
        let grindowManagedDisplay: String?
        if let activeDisplay = activeSwitchDisplayID {
            grindowManagedDisplay = activeDisplay
        } else if let guardState = pendingYankGuard,
                  now <= guardState.expiresAt,
                  currentByDisplay[guardState.displayID] == guardState.targetSpaceID {
            grindowManagedDisplay = guardState.displayID
        } else {
            grindowManagedDisplay = nil
        }

        guardAgainstEmptyDesktopYankIfMatched()

        if overlayActive { return }

        // Notify for any display whose active Space changed externally (including non-selected monitors).
        for display in displays {
            guard display.currentSpaceID != 0 else { continue }
            let previous = previousByDisplay[display.id] ?? 0
            if previous != 0
                && display.currentSpaceID != previous
                && display.id != grindowManagedDisplay
                && !interactiveManagedDisplays.contains(display.id) {
                onExternalSpaceChange?(display.id)
                break
            }
        }
    }

    private func scheduleTopologyRefresh() {
        pendingRefreshTask?.cancel()
        pendingRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self else { return }
            let oldDisplays = self.displays
            let oldSpaces = self.spaces
            self.refreshSpaces()
            if self.displays != oldDisplays || self.spaces != oldSpaces {
                self.onChange?()
            }
        }
    }

    /// Prevents macOS from yanking focus back to another Space ~400 ms after
    /// Grindow switches to an empty Desktop (technique from remixtedi/spacesuit).
    /// Bound strictly to the display and Space targeted by the Grindow switch.
    private func guardAgainstEmptyDesktopYankIfMatched() {
        guard let guardState = pendingYankGuard else { return }
        if Date() > guardState.expiresAt {
            pendingYankGuard = nil
            return
        }
        guard let display = displays.first(where: { $0.id == guardState.displayID }),
              display.currentSpaceID == guardState.targetSpaceID else {
            return
        }
        // Clear as soon as the target Space lands (whether desktop or full-screen)
        // so subsequent external switches on this display still trigger the HUD.
        pendingYankGuard = nil
        protectEmptyDesktopIfNeeded(displayID: guardState.displayID, targetSpaceID: guardState.targetSpaceID)
    }

    /// Immediately protects a newly-landed empty Desktop Space from macOS's
    /// workspaces-auto-swoosh yank (e.g. Finder pulling focus back to another Desktop).
    func protectEmptyDesktopIfNeeded(displayID: String, targetSpaceID: UInt64) {
        // Never activate Grindow if it has ANY visible normal window (e.g. Settings
        // or Grid Layout) open on another Space — activating Grindow would cause macOS
        // to yank straight back to the Space holding that window!
        let hasVisibleNormalWindow = NSApp.windows.contains { window in
            window.isVisible
                && !(window is NSPanel)
                && window.level == .normal
                && !window.collectionBehavior.contains(.canJoinAllSpaces)
        }

        let liveDisplays = displays.isEmpty ? readDisplays() : displays
        guard AppSettings.shared.stayOnEmptyDesktops,
              let display = liveDisplays.first(where: { $0.id == displayID }),
              let landed = display.spaces.first(where: { $0.id == targetSpaceID }),
              landed.type == .desktop,
              NSApp.keyWindow == nil,
              !hasVisibleNormalWindow,
              !strafe_space_has_windows(targetSpaceID) else {
            return
        }
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        // Keep the guard armed briefly so if macOS's async activeSpaceDidChange arrives
        // ~100ms after full-screen exit and tries to re-activate Finder, we block it again.
        if pendingYankGuard == nil {
            pendingYankGuard = (displayID: displayID, targetSpaceID: targetSpaceID, expiresAt: Date().addingTimeInterval(1.2))
        }
    }

    private func uuid(for id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private func screenID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    func screen(forDisplayUUID display: String) -> NSScreen? {
        NSScreen.screens.first { screenID($0).flatMap { uuid(for: $0) } == display }
    }

    func displayCenterPoint(forDisplayUUID display: String) -> CGPoint? {
        guard let screen = self.screen(forDisplayUUID: display), let number = screenID(screen) else { return nil }
        let bounds = CGDisplayBounds(number)
        return CGPoint(x: bounds.midX, y: bounds.midY)
    }

    func screenAndDisplayNumber(forDisplayUUID display: String) -> (NSScreen, CGDirectDisplayID)? {
        guard let screen = self.screen(forDisplayUUID: display), let number = screenID(screen) else { return nil }
        return (screen, number)
    }

    /// Coalesced Exposé / Mission Control check to avoid scanning the full
    /// WindowServer window list multiple times within a single swipe frame.
    func isExposeActiveCached(maxAge: TimeInterval = 0.075) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = exposeCache, now >= cached.at, (now - cached.at) <= maxAge {
            return cached.active
        }
        let active = strafe_is_expose_active()
        exposeCache = (active, now)
        return active
    }

    private func mainDisplayUUID() -> String {
        if let cached = cachedMainDisplayUUID, !cached.isEmpty {
            return cached
        }
        let resolved = uuid(for: CGMainDisplayID()) ?? ""
        cachedMainDisplayUUID = resolved
        return resolved
    }

    /// Lightweight CGS query for a single display's live current Space and ordered Space IDs.
    /// Avoids enumerating `NSScreen.screens` or parsing labels/app names inside the fast 3ms poll loop.
    private func fastSpaceState(forDisplay displayID: String) -> (currentSpaceID: UInt64, spaceIDs: [UInt64])? {
        guard strafe_cgs_available(),
              let roster = CGSCopyManagedDisplaySpaces(CGSMainConnectionID(), nil) as? [[String: Any]] else {
            return nil
        }
        let mainID = mainDisplayUUID()
        for display in roster {
            guard let rawID = display["Display Identifier"] as? String else { continue }
            let resolvedID = rawID == "Main" ? mainID : rawID
            guard resolvedID == displayID else { continue }
            let currentDict = display["Current Space"] as? [String: Any]
            let currentID = (currentDict?["ManagedSpaceID"] as? NSNumber ?? currentDict?["id64"] as? NSNumber)?.uint64Value ?? 0
            let entries = display["Spaces"] as? [[String: Any]] ?? []
            var ids: [UInt64] = []
            ids.reserveCapacity(entries.count)
            for entry in entries {
                guard let rawType = entry["type"] as? Int, rawType == 0 || rawType == 4,
                      let sid = (entry["ManagedSpaceID"] as? NSNumber ?? entry["id64"] as? NSNumber)?.uint64Value else {
                    continue
                }
                ids.append(sid)
            }
            return (currentID, ids)
        }
        return nil
    }

    func isLiveCurrentSpace(_ spaceID: UInt64, onDisplay displayID: String) -> Bool {
        fastSpaceState(forDisplay: displayID)?.currentSpaceID == spaceID
    }

    /// Computes the live signed strip delta from `displayID`'s current Space to `targetSpaceID`.
    func liveStripDelta(onDisplay displayID: String, to targetSpaceID: UInt64) -> Int? {
        guard let state = fastSpaceState(forDisplay: displayID),
              let currentIdx = state.spaceIDs.firstIndex(of: state.currentSpaceID),
              let targetIdx = state.spaceIDs.firstIndex(of: targetSpaceID) else {
            return nil
        }
        return targetIdx - currentIdx
    }

    /// Returns the display's expected current Space ID, accounting for a just-committed
    /// interactive drag whose WindowServer spring animation is still settling.
    func effectiveCurrentSpaceID(for display: DisplaySpaces) -> UInt64 {
        if let pending = pendingInteractiveTargets[display.id],
           Date() <= pending.expiresAt,
           display.spaces.contains(where: { $0.id == pending.spaceID }) {
            return pending.spaceID
        }
        return display.currentSpaceID
    }

    /// Arms the empty-desktop yank guard and immediately advances the expected current
    /// Space for `displayID` so rapid back-to-back swipes never reuse the previous Space's plan.
    func recordInteractiveCommit(displayID: String, targetSpaceID: UInt64) {
        let now = Date()
        let liveOrigin = displays.first(where: { $0.id == displayID })?.currentSpaceID ?? 0
        let originID = pendingInteractiveTargets[displayID]?.originSpaceID ?? liveOrigin
        pendingInteractiveTargets[displayID] = (originSpaceID: originID, spaceID: targetSpaceID, expiresAt: now.addingTimeInterval(1.2))
        pendingYankGuard = (displayID: displayID, targetSpaceID: targetSpaceID, expiresAt: now.addingTimeInterval(1.5))
    }

    func clearPendingInteractiveTarget(for displayID: String) {
        pendingInteractiveTargets.removeValue(forKey: displayID)
        if pendingYankGuard?.displayID == displayID {
            pendingYankGuard = nil
        }
    }

    func hasPendingInteractiveTarget(_ id: UInt64, onDisplay displayID: String) -> Bool {
        pendingInteractiveTargets[displayID]?.spaceID == id
    }

    private func readDisplays(includeAppIdentities: Bool = false) -> [DisplaySpaces] {
        guard strafe_cgs_available(),
              let roster = CGSCopyManagedDisplaySpaces(CGSMainConnectionID(), nil) as? [[String: Any]] else { return [] }
        var connected: [String: String] = [:]
        for (index, screen) in NSScreen.screens.enumerated() {
            if let number = screenID(screen), let id = uuid(for: number) {
                connected[id] = "\(index + 1): \(screen.localizedName)"
            }
        }
        // Avoid app identity lookups during the fast Space-switch polling loop.
        return DisplaySpaces.parse(
            roster, connected: connected, mainDisplayID: uuid(for: CGMainDisplayID()) ?? "",
            resolveBundleID: includeAppIdentities ? { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier } : nil
        )
    }

    func refreshSpaces() {
        displays = readDisplays(includeAppIdentities: true)
        AppSettings.shared.updateSpaces(displays)
        if !displays.contains(where: { $0.id == selectedDisplayID }) {
            selectedDisplayID = displays.first?.id ?? ""
        }
        let selected = displays.first { $0.id == selectedDisplayID }
        spaces = (selected?.spaces ?? []).map { info in
            var copy = info
            copy.label = AppSettings.shared.customName(forSpaceID: info.id) ?? info.label
            return copy
        }
        activeSpaceID = selected?.currentSpaceID ?? 0
    }

    /// Clears stale error messages once their underlying condition has resolved.
    func clearStaleErrorIfResolved() {
        guard lastError != nil else { return }
        if AccessibilityHelper.shared.isAccessibilityGranted && !strafe_is_expose_active() {
            lastError = nil
        }
    }

    func selectDisplay(_ id: String) {
        guard displays.contains(where: { $0.id == id }), id != selectedDisplayID else { return }
        selectedDisplayID = id
        refreshSpaces()
        onChange?()
    }

    /// Selects the display matching `screen`, if connected.
    @discardableResult
    func selectDisplay(for screen: NSScreen) -> String? {
        guard let number = screenID(screen), let id = uuid(for: number) else { return nil }
        selectDisplay(id)
        return id
    }

    /// Returns the UUID of the display currently under the pointer, without mutating state.
    func cursorDisplayID() -> String? {
        guard let point = CGEvent(source: nil)?.location else { return nil }
        for screen in NSScreen.screens {
            if let number = screenID(screen), CGDisplayBounds(number).contains(point), let id = uuid(for: number) {
                return id
            }
        }
        return nil
    }

    /// Called once when raw touch tracking begins, so the gesture keeps its display.
    @discardableResult
    func selectCursorDisplay() -> String? {
        guard let id = cursorDisplayID() else { return nil }
        selectDisplay(id)
        return id
    }

    func getActiveSpaceID() -> UInt64 {
        refreshSpaces()
        return activeSpaceID
    }

    var navigationSpaceID: UInt64 {
        if coordinator.displayID == selectedDisplayID, let target = coordinator.targetID {
            return target
        }
        if let pending = pendingInteractiveTargets[selectedDisplayID], Date() <= pending.expiresAt {
            return pending.spaceID
        }
        if let guardState = pendingYankGuard,
           guardState.displayID == selectedDisplayID,
           Date() <= guardState.expiresAt {
            return guardState.targetSpaceID
        }
        return activeSpaceID
    }

    @discardableResult
    func switchToSpace(id target: UInt64, direction: SwipeDirection? = nil) -> Bool {
        guard AccessibilityHelper.shared.isAccessibilityGranted else {
            lastError = "Grant Accessibility access in Settings to switch Spaces."
            return false
        }
        guard !strafe_is_expose_active() else {
            lastError = "Close Mission Control or App Exposé before navigating the grid."
            return false
        }
        let currentSpaceOnDisplay = displays.first(where: { $0.id == selectedDisplayID })?.currentSpaceID ?? activeSpaceID
        guard target != currentSpaceOnDisplay || isSwitching else {
            // Already on the requested Space with no switch in flight: pure no-op.
            lastError = nil
            return true
        }
        guard coordinator.request(target: target, display: selectedDisplayID) else {
            lastError = "Finish switching on the other display, or refresh the selected Space."
            return false
        }
        activeSwitchDisplayID = selectedDisplayID
        activeSwitchDirection = direction
        lastError = nil
        isSwitching = true
        return true
    }

    func cancelSwitching() {
        activeSwitchDisplayID = nil
        activeSwitchDirection = nil
        pendingYankGuard = nil
        pendingInteractiveTargets.removeAll()
        SpaceTransitionAnimator.shared.cancel()
        coordinator.cancel()
    }

    /// Creates a new regular Desktop Space on the currently selected display via
    /// Mission Control's Accessibility UI (no SIP disable required).
    func addDesktop() {
        guard !isAddingDesktop else { return }
        guard AccessibilityHelper.shared.isAccessibilityGranted else {
            lastError = "Grant Accessibility access in Settings to create Desktops."
            return
        }
        guard let screen = self.screen(forDisplayUUID: selectedDisplayID), let number = screenID(screen) else {
            lastError = "Selected display is not available."
            return
        }
        let bounds = CGDisplayBounds(number)
        let targetPoint = CGPoint(x: bounds.midX, y: bounds.midY)
        let isSingleDisplay = displays.count == 1 && NSScreen.screens.count == 1

        isAddingDesktop = true
        lastError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = MissionControlHelper.addDesktop(
                onDisplayContaining: targetPoint,
                allowSingleDisplayFallback: isSingleDisplay
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isAddingDesktop = false
                switch result {
                case .created:
                    self.lastError = nil
                case .missingAccessibility:
                    self.lastError = "Grant Accessibility access in Settings to create Desktops."
                case .missionControlFailed:
                    self.lastError = "Could not open Mission Control to add a Desktop."
                case .addButtonNotFound:
                    self.lastError = "Could not find the Add Desktop button in Mission Control."
                }
                self.refreshSpaces()
                self.onChange?()
            }
        }
    }

    private func postSwipe(right: Bool, display: String, steps: Int) async throws {
        guard AccessibilityHelper.shared.isAccessibilityGranted, !strafe_is_expose_active(),
              let screen = self.screen(forDisplayUUID: display), let number = screenID(screen) else {
            swipeLog.log("postSwipe unavailable (ax=\(AccessibilityHelper.shared.isAccessibilityGranted) expose=\(strafe_is_expose_active()) display=\(display, privacy: .public))")
            throw SpaceSwitchCoordinator.Failure.unavailable
        }
        // Arm the empty-desktop yank guard only when a real swipe is actually dispatched.
        if let targetID = coordinator.targetID {
            pendingYankGuard = (displayID: display, targetSpaceID: targetID, expiresAt: Date().addingTimeInterval(1.5))
        }
        let bounds = CGDisplayBounds(number)
        let point = CGPoint(x: bounds.midX, y: bounds.midY)
        let speed = AppSettings.shared.transitionSpeed

        // For vertical row switches (or non-adjacent multi-Space jumps) in Smooth/Quick mode,
        // freeze the current screen with ScreenCaptureKit, switch instantly underneath (hiding
        // any intermediate horizontal Spaces), and smoothly slide the old screen away in `direction`.
        let useDirectionalOverlay: Bool
        if speed != .instant, let dir = activeSwitchDirection, (dir == .up || dir == .down || steps > 1) {
            let originSpaceID = displays.first(where: { $0.id == display })?.currentSpaceID ?? 0
            useDirectionalOverlay = await SpaceTransitionAnimator.shared.prepare(
                screen: screen,
                displayNumber: number,
                direction: dir,
                displayID: display,
                originSpaceID: originSpaceID
            )
        } else {
            SpaceTransitionAnimator.shared.finishCommitSlideImmediatelyIfNeeded()
            useDirectionalOverlay = false
        }

        if useDirectionalOverlay || steps > 1 || speed == .instant {
            // A synchronous C loop posts the whole route before yielding. Verify
            // only after posting; do not deliberately present each intermediate Space.
            guard steps > 0, steps <= 128,
                  strafe_post_switch_gestures(right ? StrafeDirectionRight : StrafeDirectionLeft, UInt32(steps), point) else {
                SpaceTransitionAnimator.shared.cancel()
                throw SpaceSwitchCoordinator.Failure.postFailed
            }
            return
        }
        let sign: Double = right ? 1 : -1
        let rate = AppSettings.shared.swipeSpeed
        let rampSteps = speed == .smooth ? 6 : 4
        let rampInterval = UInt64(Double(speed.rampNanoseconds) / rate / Double(rampSteps))
        let targetProgress = SwipeResponse.glideTarget
        guard strafe_post_dock_swipe_phase(1, 0, 0, point) else { throw SpaceSwitchCoordinator.Failure.postFailed }
        do {
            for step in 1...rampSteps {
                try Task.checkCancellation()
                let t = Double(step) / Double(rampSteps)
                // Smooth ease-out curve, velocity = 0 during Changed (matches macOS native Dock swipes).
                let eased = 1.0 - pow(1.0 - t, 2.0)
                guard strafe_post_dock_swipe_phase(2, sign * targetProgress * eased, 0, point) else {
                    throw SpaceSwitchCoordinator.Failure.postFailed
                }
                if step < rampSteps {
                    try await Task.sleep(nanoseconds: rampInterval)
                }
            }
            // Match the interactive release so queued swipes don't wait for a slow Dock spring.
            let velocity = sign * SwipeResponse.glideVelocity(speed: speed, rate: rate)
            guard strafe_post_dock_swipe_phase(4, sign * targetProgress, velocity, point) else {
                throw SpaceSwitchCoordinator.Failure.postFailed
            }
        } catch {
            // Always close a started gesture, including cancellation on disable/unplug.
            _ = strafe_post_dock_swipe_phase(8, 0, 0, point)
            throw error
        }
    }
}
