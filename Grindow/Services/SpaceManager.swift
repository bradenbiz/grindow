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

    private var observers: [NSObjectProtocol] = []
    private var pendingRefreshTask: Task<Void, Never>?
    /// Tracks an in-flight Grindow switch so its own activeSpaceDidChange notification
    /// is not misclassified as an external macOS Space change.
    private var activeSwitchDisplayID: String?
    /// Binds the empty-desktop yank guard strictly to an actual Grindow transition.
    private var pendingYankGuard: (displayID: String, targetSpaceID: UInt64, expiresAt: Date)?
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
            self?.refreshSpaces()
            self?.onChange?()
        }
        worker.onFinish = { [weak self] error in
            guard let self else { return }
            let finishedDisplayID = self.activeSwitchDisplayID
            self.isSwitching = false
            self.activeSwitchDisplayID = nil
            self.lastError = error?.localizedDescription
            self.refreshSpaces()
            // Update only the completed switch's display baseline so an external
            // switch on another monitor whose notification arrives next isn't masked.
            if let finishedDisplayID,
               let finishedDisplay = self.displays.first(where: { $0.id == finishedDisplayID }) {
                self.lastObservedSpaceByDisplay[finishedDisplayID] = finishedDisplay.currentSpaceID
            }
            self.onChange?()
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
        let currentByDisplay = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0.currentSpaceID) })
        lastObservedSpaceByDisplay = currentByDisplay
        onChange?()

        // Track switch ownership separately from the yank guard: only filter out
        // notifications belonging to a currently in-flight Grindow switch or the
        // exact Space that just landed.
        let grindowManagedDisplay: String?
        if let activeDisplay = activeSwitchDisplayID {
            grindowManagedDisplay = activeDisplay
        } else if let guardState = pendingYankGuard,
                  Date() <= guardState.expiresAt,
                  currentByDisplay[guardState.displayID] == guardState.targetSpaceID {
            grindowManagedDisplay = guardState.displayID
        } else {
            grindowManagedDisplay = nil
        }

        guardAgainstEmptyDesktopYankIfMatched()

        // Notify for any display whose active Space changed externally (including non-selected monitors).
        for display in displays {
            guard display.currentSpaceID != 0 else { continue }
            let previous = previousByDisplay[display.id] ?? 0
            if previous != 0 && display.currentSpaceID != previous && display.id != grindowManagedDisplay {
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
        guard AppSettings.shared.stayOnEmptyDesktops,
              let landed = display.spaces.first(where: { $0.id == guardState.targetSpaceID }),
              landed.type == .desktop,
              NSApp.keyWindow == nil,
              !strafe_space_has_windows(guardState.targetSpaceID) else {
            return
        }
        NSApp.activate(ignoringOtherApps: true)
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

    private func readDisplays() -> [DisplaySpaces] {
        guard strafe_cgs_available(),
              let roster = CGSCopyManagedDisplaySpaces(CGSMainConnectionID(), nil) as? [[String: Any]] else { return [] }
        var connected: [String: String] = [:]
        for (index, screen) in NSScreen.screens.enumerated() {
            if let number = screenID(screen), let id = uuid(for: number) {
                connected[id] = "\(index + 1): \(screen.localizedName)"
            }
        }
        return DisplaySpaces.parse(roster, connected: connected, mainDisplayID: uuid(for: CGMainDisplayID()) ?? "")
    }

    func refreshSpaces() {
        displays = readDisplays()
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
        coordinator.displayID == selectedDisplayID ? (coordinator.targetID ?? activeSpaceID) : activeSpaceID
    }

    @discardableResult
    func switchToSpace(id target: UInt64) -> Bool {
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
        lastError = nil
        isSwitching = true
        return true
    }

    func cancelSwitching() {
        activeSwitchDisplayID = nil
        pendingYankGuard = nil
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
            throw SpaceSwitchCoordinator.Failure.unavailable
        }
        // Arm the empty-desktop yank guard only when a real swipe is actually dispatched.
        if let targetID = coordinator.targetID {
            pendingYankGuard = (displayID: display, targetSpaceID: targetID, expiresAt: Date().addingTimeInterval(1.5))
        }
        let bounds = CGDisplayBounds(number)
        let point = CGPoint(x: bounds.midX, y: bounds.midY)
        let speed = AppSettings.shared.transitionSpeed
        if steps > 1 || speed == .instant {
            // A synchronous C loop posts the whole route before yielding. Verify
            // only after posting; do not deliberately present each intermediate Space.
            guard steps > 0, steps <= 128,
                  strafe_post_switch_gestures(right ? StrafeDirectionRight : StrafeDirectionLeft, UInt32(steps), point) else {
                throw SpaceSwitchCoordinator.Failure.postFailed
            }
            return
        }
        let sign: Double = right ? 1 : -1
        guard strafe_post_dock_swipe_phase(1, 0, 0, point) else { throw SpaceSwitchCoordinator.Failure.postFailed }
        do {
            for step in 1...6 {
                try Task.checkCancellation()
                let fraction = Double(step) / 6
                guard strafe_post_dock_swipe_phase(2, sign * 0.35 * fraction, sign * 130 * fraction, point) else {
                    throw SpaceSwitchCoordinator.Failure.postFailed
                }
                try await Task.sleep(nanoseconds: speed.rampNanoseconds / 6)
            }
            guard strafe_post_dock_swipe_phase(4, sign * 0.35, sign * 130, point) else {
                throw SpaceSwitchCoordinator.Failure.postFailed
            }
        } catch {
            // Always close a started gesture, including cancellation on disable/unplug.
            _ = strafe_post_dock_swipe_phase(8, 0, 0, point)
            throw error
        }
    }
}
