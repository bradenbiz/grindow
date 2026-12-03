import Cocoa
import CoreGraphics

// MARK: - Event tap callbacks (cannot capture)

private let detectTapCallback: CGEventTapCallBack = { _, type, event, _ in
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        DispatchQueue.main.async { GestureInterceptor.shared.reenableTaps() }
    case .leftMouseDown, .leftMouseDragged:
        GestureInterceptor.shared.handleLeftMouseButton(down: true)
    case .leftMouseUp:
        GestureInterceptor.shared.handleLeftMouseButton(down: false)
    case .rightMouseDown, .otherMouseDown:
        GestureInterceptor.shared.handleNonLeftMousePress()
    default:
        GestureInterceptor.shared.handleGestureEvent(event)
    }
    return Unmanaged.passUnretained(event)
}

private let dockSuppressTapCallback: CGEventTapCallBack = { _, type, event, _ in
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        DispatchQueue.main.async { GestureInterceptor.shared.reenableTaps() }
        return Unmanaged.passUnretained(event)
    default:
        return GestureInterceptor.shared.handleDockControlEvent(event)
    }
}

// MARK: - GestureInterceptor

/// Detects three-finger trackpad swipes using a split two-tap architecture:
///
/// 1. **Listen-only detection tap** (`NSEvent.EventType.gesture` + pointer buttons):
///    Reads indirect, non-resting finger contacts via `NSEvent.allTouches()` and
///    feeds `SwipeInputPipeline` (`TouchFilter` + `ThreeFingerSwipeRecognizer`).
///    Being listen-only adds zero cursor latency (see AltTab #5911).
///
/// 2. **Active Dock-control suppression tap** (`kCGSEventDockControl` only):
///    Only wakes up during actual macOS Dock swipes (never on cursor movement or
///    ordinary scrolling). Coordinates per-gesture ownership with `SwipeInputPipeline`
///    so either Grindow suppresses a 3-finger native Dock swipe and navigates, or
///    if macOS already received it, Grindow skips rather than double-switching.
///    4-finger gestures, Mission Control navigation, Magic Mouse swipes, and
///    Grindow's own tagged synthetic bursts pass through untouched.
class GestureInterceptor: NSObject, ObservableObject {
    static let shared = GestureInterceptor()

    @Published var isActive: Bool = false
    @Published var isDockSuppressionActive: Bool = false

    /// Called when a three-finger touch begins (to lock the display under the cursor).
    var onGestureBegan: (() -> Void)?
    /// Called when a three-finger swipe is recognized (after inversion), together with
    /// whether macOS's native Dock swipe for this gesture already passed through.
    var onSwipe: ((SwipeDirection, Bool) -> Void)?

    // MARK: - State (main thread only; both taps run on the main run loop)

    private var wantsRunning = false
    private var detectTap: CFMachPort?
    private var detectSource: CFRunLoopSource?
    private var dockSuppressTap: CFMachPort?
    private var dockSuppressSource: CFRunLoopSource?
    private var healthTimer: Timer?
    private var wakeObserver: NSObjectProtocol?

    private var pipeline = SwipeInputPipeline()
    private var touchIDs = StableTouchIDs<String>()
    private var leftButtonDown = false
    private var suppressingDockSwipe = false
    private let ownPID = Int64(getpid())

    private override init() {}

    // MARK: - Start / Stop

    func start() {
        wantsRunning = true
        installHealthMonitorIfNeeded()
        installWakeObserverIfNeeded()
        reconcileTaps()
    }

    func stop() {
        wantsRunning = false
        teardownHealthMonitor()
        teardownWakeObserver()
        teardownTaps()
        resetState()
        updatePublishedState()
        swipeLog.log("gesture interceptor stopped")
    }

    /// macOS can disable a tap after a timeout or under load; re-enable or recreate it.
    fileprivate func reenableTaps() {
        guard wantsRunning else { return }
        resetState()
        reconcileTaps()
    }

    private func resetState() {
        pipeline.reset()
        touchIDs.reset()
        leftButtonDown = false
        suppressingDockSwipe = false
    }

    private func reconcileTaps() {
        guard wantsRunning else { return }
        guard AXIsProcessTrusted() else {
            teardownTaps()
            resetState()
            updatePublishedState()
            return
        }

        // 1. Listen-only gesture detection tap
        if let tap = detectTap {
            if !CFMachPortIsValid(tap) {
                teardownDetectTap()
            } else if !CGEvent.tapIsEnabled(tap: tap) {
                resetState()
                CGEvent.tapEnable(tap: tap, enable: true)
                if !CGEvent.tapIsEnabled(tap: tap) {
                    teardownDetectTap()
                }
            }
        }
        if detectTap == nil {
            createDetectTap()
        }

        // 2. Active Dock-control suppression tap (only sees event type 30)
        if let tap = dockSuppressTap {
            if !CFMachPortIsValid(tap) {
                teardownDockSuppressTap()
            } else if !CGEvent.tapIsEnabled(tap: tap) {
                suppressingDockSwipe = false
                CGEvent.tapEnable(tap: tap, enable: true)
                if !CGEvent.tapIsEnabled(tap: tap) {
                    teardownDockSuppressTap()
                }
            }
        }
        if dockSuppressTap == nil {
            createDockSuppressTap()
        }

        updatePublishedState()
    }

    private func createDetectTap() {
        let mask = (CGEventMask(1) << CGEventMask(NSEvent.EventType.gesture.rawValue))
            | (CGEventMask(1) << CGEventMask(CGEventType.leftMouseDown.rawValue))
            | (CGEventMask(1) << CGEventMask(CGEventType.leftMouseDragged.rawValue))
            | (CGEventMask(1) << CGEventMask(CGEventType.leftMouseUp.rawValue))
            | (CGEventMask(1) << CGEventMask(CGEventType.rightMouseDown.rawValue))
            | (CGEventMask(1) << CGEventMask(CGEventType.otherMouseDown.rawValue))

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: detectTapCallback,
            userInfo: nil
        ) else {
            swipeLog.log("could not create listen-only gesture tap (Accessibility not granted?)")
            return
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        detectTap = tap
        detectSource = source
        swipeLog.log("gesture detection tap started")
    }

    private func createDockSuppressTap() {
        let mask = CGEventMask(strafe_dock_control_tap_mask())
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: dockSuppressTapCallback,
            userInfo: nil
        ) else {
            swipeLog.log("could not create Dock-control suppression tap")
            return
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        dockSuppressTap = tap
        dockSuppressSource = source
        swipeLog.log("Dock-control suppression tap started")
    }

    private func teardownTaps() {
        teardownDetectTap()
        teardownDockSuppressTap()
    }

    private func teardownDetectTap() {
        if let tap = detectTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = detectSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        detectTap = nil
        detectSource = nil
    }

    private func teardownDockSuppressTap() {
        if let tap = dockSuppressTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = dockSuppressSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        dockSuppressTap = nil
        dockSuppressSource = nil
        suppressingDockSwipe = false
    }

    private func updatePublishedState() {
        let detectRunning = detectTap.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false
        let suppressRunning = dockSuppressTap.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false
        if isActive != detectRunning { isActive = detectRunning }
        if isDockSuppressionActive != suppressRunning { isDockSuppressionActive = suppressRunning }
    }

    private func installHealthMonitorIfNeeded() {
        guard healthTimer == nil else { return }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.reconcileTaps()
        }
        healthTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func teardownHealthMonitor() {
        healthTimer?.invalidate()
        healthTimer = nil
    }

    private func installWakeObserverIfNeeded() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.resetState()
            self?.reconcileTaps()
        }
    }

    private func teardownWakeObserver() {
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }
    }

    // MARK: - Pointer & Gesture Handling

    fileprivate func handleLeftMouseButton(down: Bool) {
        leftButtonDown = down
        if down {
            pipeline.pointerPressed()
        }
    }

    fileprivate func handleNonLeftMousePress() {
        // Right/other clicks suppress an in-progress touch sequence without
        // latching `leftButtonDown` (whose release is tracked separately).
        pipeline.pointerPressed()
    }

    private func isPointerButtonDown() -> Bool {
        if leftButtonDown || NSEvent.pressedMouseButtons != 0 { return true }
        if CGEventSource.buttonState(.combinedSessionState, button: .left) { return true }
        return false
    }

    fileprivate func handleGestureEvent(_ cgEvent: CGEvent) {
        guard detectTap != nil else { return }
        // Ignore Grindow's own synthetic events (tagged or matching our PID).
        if strafe_event_source_user_data(cgEvent) == strafe_synthetic_event_tag()
            || cgEvent.getIntegerValueField(.eventSourceUnixProcessID) == ownPID {
            return
        }

        var touchingRaw: [(identity: String, x: Float, y: Float)] = []
        var beganCount = 0
        var lifted = false
        let timestamp = ProcessInfo.processInfo.systemUptime

        autoreleasepool {
            guard let event = NSEvent(cgEvent: cgEvent) else { return }
            for touch in event.allTouches() {
                guard touch.type == .indirect else { continue }
                switch TouchReport.classify(phase: touch.phase) {
                case .lifted:
                    lifted = true
                case .touching(let began):
                    guard !touch.isResting else { continue }
                    var point = NSPoint.zero
                    guard grindow_touch_normalized_position(touch, &point) else { continue }
                    if began { beganCount += 1 }
                    touchingRaw.append((String(describing: touch.identity), Float(point.x), Float(point.y)))
                case .ignored:
                    break
                }
            }
        }

        let ids = touchIDs.ids(for: touchingRaw.map(\.identity))
        let contacts = zip(ids, touchingRaw).map { id, raw in
            TouchPoint(id: id, x: raw.x, y: raw.y)
        }

        if contacts.isEmpty && !CGEventSource.buttonState(.combinedSessionState, button: .left) {
            leftButtonDown = false
        }

        let report = TouchReport(touching: contacts, beganCount: beganCount, lifted: lifted)
        let outputs = pipeline.process(report, at: timestamp, pointerButtonDown: isPointerButtonDown())

        // Callbacks may post a burst of gestures; keep that out of the tap callback.
        for output in outputs {
            DispatchQueue.main.async { self.deliver(output) }
        }
    }

    // MARK: - Active Dock-Control Suppression

    fileprivate func handleDockControlEvent(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        let passthrough = Unmanaged.passUnretained(cgEvent)
        guard dockSuppressTap != nil, AppSettings.shared.isEnabled else { return passthrough }

        let cgsType = strafe_event_cgs_type(cgEvent)
        guard cgsType == strafe_cgs_event_dock_control() else { return passthrough }

        // Always pass through Grindow's own synthetic gestures and other apps' synthetic events.
        if strafe_event_source_user_data(cgEvent) == strafe_synthetic_event_tag()
            || strafe_event_source_pid(cgEvent) != 0 {
            return passthrough
        }

        guard strafe_event_hid_type(cgEvent) == strafe_iohid_event_dock_swipe() else {
            return passthrough
        }

        let phase = strafe_event_gesture_phase(cgEvent)
        let motion = strafe_event_swipe_motion(cgEvent)

        if phase == strafe_gesture_phase_began() {
            suppressingDockSwipe = false

            let axis: DockSwipeAxis
            if motion == strafe_gesture_motion_horizontal() {
                axis = .horizontal
            } else if motion == strafe_gesture_motion_vertical() {
                axis = .vertical
            } else {
                return passthrough
            }

            let status = NativeTrackpadGestures.currentStatus()
            let axisClaimedByMacOS = (axis == .horizontal)
                ? status.claimsHorizontalDockSwipe
                : status.claimsVerticalSwipes

            let now = ProcessInfo.processInfo.systemUptime
            let shouldSuppress = pipeline.handleDockSwipeBegan(
                axis: axis,
                at: now,
                axisClaimedByMacOS: axisClaimedByMacOS,
                exposeActive: strafe_is_expose_active()
            )
            if shouldSuppress {
                suppressingDockSwipe = true
                return nil
            }
            return passthrough
        }

        guard suppressingDockSwipe else { return passthrough }

        if phase == strafe_gesture_phase_changed() {
            return nil
        }

        if phase == strafe_gesture_phase_ended() {
            suppressingDockSwipe = false
            if strafe_uses_iohid_payload() {
                // macOS 27 needs the terminal event with zeroed motion so Dock closes its gesture state.
                strafe_clear_swipe_motion(cgEvent)
                return passthrough
            }
            return nil
        }

        if phase == strafe_gesture_phase_cancelled() {
            suppressingDockSwipe = false
            return nil
        }

        return nil
    }

    /// Hands a pipeline output to the app. Live frames and the debug
    /// injection below both come through here, so they share everything
    /// after recognition, including inversion.
    private func deliver(_ output: SwipeInputPipeline.Output) {
        switch output {
        case .began:
            onGestureBegan?()
        case .swipe(let direction, let nativeDockPassedThrough):
            onSwipe?(AppSettings.shared.invertSwipes ? direction.reversed : direction, nativeDockPassedThrough)
        }
    }

    // MARK: - Debug swipe injection

    #if DEBUG
    /// Debug builds only: lets a script stand in for the trackpad, for testing
    /// without physical swiping. Post the distributed notification
    /// `com.grindow.debug.swipe` with `userInfo["direction"]` set to "up",
    /// "down", "left" or "right" (`Scripts/vm/swipe.swift` does this).
    static let debugSwipeNotification = Notification.Name("com.grindow.debug.swipe")

    func startDebugSwipeInjection() {
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(debugSwipeReceived(_:)),
            name: Self.debugSwipeNotification,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        swipeLog.log("debug swipe injection listening for \(Self.debugSwipeNotification.rawValue, privacy: .public)")
    }

    @objc private func debugSwipeReceived(_ note: Notification) {
        let raw = note.userInfo?["direction"] as? String
        let direction: SwipeDirection?
        switch raw {
        case "up": direction = .up
        case "down": direction = .down
        case "left": direction = .left
        case "right": direction = .right
        default: direction = nil
        }
        guard let direction else {
            swipeLog.log("debug swipe ignored, bad direction \(raw ?? "nil", privacy: .public)")
            return
        }
        swipeLog.log("debug swipe \(String(describing: direction), privacy: .public) received")
        DispatchQueue.main.async {
            self.deliver(.began)
            self.deliver(.swipe(direction, nativeDockPassedThrough: false))
        }
    }
    #endif
}
