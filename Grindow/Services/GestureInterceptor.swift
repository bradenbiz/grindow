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

private let scrollTapCallback: CGEventTapCallBack = { _, type, event, _ in
    guard type == .scrollWheel else { return Unmanaged.passUnretained(event) }
    return GestureInterceptor.shared.handleScroll(event)
}

// MARK: - GestureInterceptor

/// Detects three-finger trackpad swipes using separate event taps:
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
///
/// 3. **Scroll tap**: disabled until Grindow owns a vertical swipe, so
///    ordinary scrolling does not wait for Grindow's main run loop.
class GestureInterceptor: NSObject, ObservableObject {
    static let shared = GestureInterceptor()

    @Published var isActive: Bool = false
    @Published var isDockSuppressionActive: Bool = false

    /// Called when a three-finger touch begins (to lock the display under the cursor).
    var onGestureBegan: (() -> Void)?
    /// Called as soon as three-finger swipe motion is detected (in any direction)
    /// so the HUD can appear immediately while the swipe is in progress.
    var onSwipeMotionDetected: (() -> Void)?
    /// Called when a three-finger gesture ends or is cancelled so a held HUD can dismiss.
    var onSwipeMotionEnded: (() -> Void)?
    /// Called when a three-finger swipe is recognized (after inversion), together with
    /// whether macOS's native Dock swipe for this gesture already passed through.
    var onSwipe: ((SwipeDirection, Bool) -> Void)?
    /// Queried once horizontal 3-finger motion locks; returning `.ready(plan)` starts live
    /// 1:1 horizontal finger-following via WindowServer's native Dock-swipe stream.
    var onQueryInteractiveHorizontal: ((SwipeDirection) -> DragPlanQuery<InteractiveHorizontalPlan>)?
    #if DEBUG
    var onDebugSelectDisplay: ((String) -> Void)?
    #endif
    /// Called when a live 1:1 horizontal drag begins so any finishing overlay slide can tear down.
    var onInteractiveHorizontalBegan: (() -> Void)?
    /// Called during live 1:1 horizontal dragging when the previewed destination changes.
    var onInteractiveHorizontalPreview: ((UInt64?) -> Void)?
    /// Called after a live 1:1 horizontal drag finishes (committed or cancelled).
    var onInteractiveHorizontalFinished: ((InteractiveHorizontalOutcome) -> Void)?
    /// True while a brisk early-lift horizontal glide is posting its final Changed/Ended frames.
    var isHorizontalGlideActive: Bool { horizontalGlideTask != nil }
    var isTrackingSwipe: Bool { pipeline.isTouching || isHorizontalGlideActive }
    /// Queried for 1:1 ScreenCaptureKit-backed vertical, non-adjacent, or edge drags.
    var onQueryInteractiveOverlay: ((SwipeDirection) -> DragPlanQuery<InteractiveOverlayPlan>)?
    var onInteractiveOverlayBegan: ((InteractiveOverlayPlan, Double) -> Void)?
    var onInteractiveOverlayChanged: ((Double) -> Void)?
    var onInteractiveOverlayFinished: ((InteractiveOverlayPlan, Double, Double, Bool) -> Void)?

    // MARK: - State (main thread only; both taps run on the main run loop)

    private var wantsRunning = false
    private var detectTap: CFMachPort?
    private var detectSource: CFRunLoopSource?
    private var dockSuppressTap: CFMachPort?
    private var dockSuppressSource: CFRunLoopSource?
    private var scrollTap: CFMachPort?
    private var scrollSource: CFRunLoopSource?
    private var watchingScroll = false
    private var healthTimer: Timer?
    private var wakeObserver: NSObjectProtocol?

    private var pipeline = SwipeInputPipeline()
    private var interactiveDrag = InteractiveHorizontalDrag()
    private var overlayDrag = InteractiveOverlayDrag()
    private var horizontalGlideTask: Task<Void, Never>?
    private var horizontalGlideID: UInt64 = 0
    private var pendingGlide: (point: CGPoint, target: Double, velocity: Double)?
    /// Flushes a missed `.ended` lift if `TouchFilter` held a short/empty frame and silence follows.
    private var liftFlushTask: Task<Void, Never>?
    private var suppressDiscreteForGesture = false
    /// Prevents starting an interactive drag after a discrete `.swipe` already fired for this gesture.
    private var discreteDispatchedForGesture = false
    private var motionStartCenter: (x: Float, y: Float)?
    private var motionDetectedForGesture = false
    private var lastPreviewTargetID: UInt64?
    private var touchIDs = StableTouchIDs<TouchIdentityKey>()
    private var leftButtonDown = false
    private var suppressingDockSwipe = false
    private let ownPID = Int64(getpid())
    #if DEBUG
    private var debugMaxFingers = 0
    private var debugMaxResting = 0
    private var debugFrames = 0
    private var debugEmptyFrames = 0
    private var debugBeganEvents = 0
    private var debugEmitted = false
    private var debugSawPointerDown = false
    private var debugStartCenter: (x: Float, y: Float)?
    private var debugPeakDX: Float = 0
    private var debugPeakDY: Float = 0
    #endif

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
        liftFlushTask?.cancel()
        liftFlushTask = nil
        closeHorizontalGlide(cancelled: true)
        let prevPlan = interactiveDrag.activePlan
        let abortActions = interactiveDrag.abort()
        executeInteractiveActions(abortActions, plan: prevPlan)
        executeOverlayActions(overlayDrag.abort())
        endMotionIfActive()
        suppressDiscreteForGesture = false
        discreteDispatchedForGesture = false
        pipeline.reset()
        updateScrollTap()
        touchIDs.reset()
        leftButtonDown = false
        suppressingDockSwipe = false
    }

    private func endMotionIfActive(notify: Bool = true) {
        let wasDetected = motionDetectedForGesture
        motionStartCenter = nil
        motionDetectedForGesture = false
        lastPreviewTargetID = nil
        if wasDetected && notify {
            DispatchQueue.main.async { self.onSwipeMotionEnded?() }
        }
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

        if let tap = scrollTap, !CFMachPortIsValid(tap) {
            teardownScrollTap()
        }
        if scrollTap == nil { createScrollTap() }
        if let tap = scrollTap { watchingScroll = CGEvent.tapIsEnabled(tap: tap) }
        updateScrollTap()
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

    private func createScrollTap() {
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1) << CGEventType.scrollWheel.rawValue,
            callback: scrollTapCallback, userInfo: nil
        ) else {
            swipeLog.log("could not create swipe scroll tap")
            return
        }
        CGEvent.tapEnable(tap: tap, enable: false)
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        scrollTap = tap
        scrollSource = source
    }

    private func updateScrollTap() {
        guard let tap = scrollTap else { return }
        let needed = pipeline.watchesScroll(at: ProcessInfo.processInfo.systemUptime)
        guard needed != watchingScroll else { return }
        CGEvent.tapEnable(tap: tap, enable: needed)
        watchingScroll = needed
    }

    fileprivate func handleScroll(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let suppress = pipeline.shouldSuppressScroll(event, at: ProcessInfo.processInfo.systemUptime)
        updateScrollTap()
        return suppress ? nil : Unmanaged.passUnretained(event)
    }

    private func teardownScrollTap() {
        if let source = scrollSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap = scrollTap { CFMachPortInvalidate(tap) }
        scrollSource = nil
        scrollTap = nil
        watchingScroll = false
    }

    private func teardownTaps() {
        teardownScrollTap()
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
            NativeTrackpadGestures.invalidateStatusCache()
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
        #if DEBUG
        if isDebugDragRunning { return }
        #endif
        leftButtonDown = down
        if down {
            let plan = interactiveDrag.activePlan
            let actions = interactiveDrag.abort()
            executeInteractiveActions(actions, plan: plan)
            executeOverlayActions(overlayDrag.abort())
            pipeline.pointerPressed()
            updateScrollTap()
        }
    }

    fileprivate func handleNonLeftMousePress() {
        #if DEBUG
        if isDebugDragRunning { return }
        #endif
        // Right/other clicks suppress an in-progress touch sequence without
        // latching `leftButtonDown` (whose release is tracked separately).
        let plan = interactiveDrag.activePlan
        let actions = interactiveDrag.abort()
        executeInteractiveActions(actions, plan: plan)
        executeOverlayActions(overlayDrag.abort())
        pipeline.pointerPressed()
        updateScrollTap()
    }

    private func isPointerButtonDown() -> Bool {
        if leftButtonDown || NSEvent.pressedMouseButtons != 0 { return true }
        if CGEventSource.buttonState(.combinedSessionState, button: .left) { return true }
        return false
    }

    fileprivate func handleGestureEvent(_ cgEvent: CGEvent) {
        guard detectTap != nil else { return }
        #if DEBUG
        if isDebugDragRunning { return }
        #endif
        // Ignore Grindow's own synthetic events (tagged or matching our PID).
        if strafe_event_source_user_data(cgEvent) == strafe_synthetic_event_tag()
            || cgEvent.getIntegerValueField(.eventSourceUnixProcessID) == ownPID {
            return
        }

        var touchingRaw: [(identity: TouchIdentityKey, x: Float, y: Float)] = []
        var endedRaw: [(identity: TouchIdentityKey, x: Float, y: Float)] = []
        var beganCount = 0
        var lifted = false
        var restingCount = 0
        var aspectRatio: Double = 1.0
        let timestamp = ProcessInfo.processInfo.systemUptime

        autoreleasepool {
            guard let event = NSEvent(cgEvent: cgEvent) else { return }
            for touch in event.allTouches() {
                guard touch.type == .indirect else { continue }
                if aspectRatio == 1.0 {
                    var devSize = NSSize.zero
                    if grindow_touch_device_size(touch, &devSize), devSize.width > 10, devSize.height > 10 {
                        aspectRatio = min(2.0, max(1.0, Double(devSize.width / devSize.height)))
                    }
                }
                switch TouchReport.classify(phase: touch.phase) {
                case .lifted:
                    lifted = true
                    // Capture final positions of cleanly ended (not cancelled) non-resting touches
                    // so fast flicks and staggered lifts preserve the final movement frame.
                    if !touch.isResting && !touch.phase.isDisjoint(with: .ended) && touch.phase.isDisjoint(with: .cancelled) {
                        var point = NSPoint.zero
                        if grindow_touch_normalized_position(touch, &point),
                           point.x.isFinite, point.y.isFinite,
                           point.x >= -0.1, point.x <= 1.1,
                           point.y >= -0.1, point.y <= 1.1 {
                            endedRaw.append((TouchIdentityKey(touch.identity), Float(point.x), Float(point.y)))
                        }
                    }
                case .touching(let began):
                    if touch.isResting {
                        restingCount += 1
                        continue
                    }
                    var point = NSPoint.zero
                    guard grindow_touch_normalized_position(touch, &point) else { continue }
                    if began { beganCount += 1 }
                    touchingRaw.append((TouchIdentityKey(touch.identity), Float(point.x), Float(point.y)))
                case .ignored:
                    break
                }
            }
        }

        // Look up already-tracked IDs for ended touches BEFORE pruning `touchIDs` on lift.
        let liftedContacts: [TouchPoint] = endedRaw.compactMap { raw in
            guard let id = touchIDs.existingID(for: raw.identity) else { return nil }
            return TouchPoint(id: id, x: raw.x, y: raw.y)
        }

        // Never prune active finger IDs on non-lift frames: macOS emits transient
        // empty/partial allTouches() reports mid-swipe, and wiping IDs before
        // TouchFilter skips them would assign fresh IDs and reset tracking on the next frame.
        let ids = touchIDs.ids(for: touchingRaw.map(\.identity), prune: lifted)
        let contacts = zip(ids, touchingRaw).map { id, raw in
            TouchPoint(id: id, x: raw.x, y: raw.y)
        }

        if contacts.isEmpty && !CGEventSource.buttonState(.combinedSessionState, button: .left) {
            leftButtonDown = false
        }

        let pointerDown = isPointerButtonDown()
        let report = TouchReport(
            touching: contacts,
            beganCount: beganCount,
            lifted: lifted,
            liftedContacts: liftedContacts,
            aspectRatio: aspectRatio
        )
        processTouchReport(report, at: timestamp, pointerDown: pointerDown, restingCount: restingCount)
    }

    private func scheduleLiftFlushIfNeeded() {
        guard liftFlushTask == nil,
              pipeline.isHoldingShortReport,
              (interactiveDrag.isActive || overlayDrag.isActive) else {
            return
        }
        let holdNs = UInt64((pipeline.touchFilter.partialHoldSeconds + 0.005) * 1_000_000_000)
        liftFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: holdNs)
            guard !Task.isCancelled, let self else { return }
            self.liftFlushTask = nil
            guard self.pipeline.isHoldingShortReport,
                  (self.interactiveDrag.isActive || self.overlayDrag.isActive) else {
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            self.processTouchReport(
                TouchReport(touching: [], beganCount: 0, lifted: true),
                at: now,
                pointerDown: self.isPointerButtonDown()
            )
        }
    }

    private func processTouchReport(_ report: TouchReport, at timestamp: TimeInterval, pointerDown: Bool, restingCount: Int = 0) {
        defer { updateScrollTap() }
        let contacts = report.touching
        let lifted = report.lifted
        let outputs = pipeline.process(report, at: timestamp, pointerButtonDown: pointerDown)

        var suppressDiscreteThisFrame = suppressDiscreteForGesture

        // Finish the old drag before .began selects the new display. Both
        // finish callbacks clear activeSwipeDisplayID, so running them later
        // can send the next swipe to the display under the moving pointer.
        if pipeline.lastAccepted?.restart == true {
            closeHorizontalGlide(cancelled: false)
            let prevPlan = interactiveDrag.activePlan
            let liftActions = interactiveDrag.finishOnLift(at: timestamp)
            let overlayActions = overlayDrag.finishOnLift(at: timestamp)
            if !liftActions.isEmpty || !overlayActions.isEmpty {
                suppressDiscreteThisFrame = true
            }
            executeInteractiveActions(liftActions, plan: prevPlan)
            executeOverlayActions(overlayActions)
            endMotionIfActive(notify: liftActions.isEmpty && overlayActions.isEmpty)
            suppressDiscreteForGesture = false
            discreteDispatchedForGesture = false
        }

        // Handle `.began` synchronously BEFORE drag queries so any finishing horizontal
        // glide closes cleanly and speculative snapshot prefetch starts at t = 0ms.
        var deliveredBeganSync = false
        for output in outputs {
            if case .began = output {
                closeHorizontalGlide(cancelled: false)
                overlayDrag.edgeRubberBandLimit = AppSettings.shared.edgeBounceDistance
                onGestureBegan?()
                deliveredBeganSync = true
            }
        }

        // Drive 1:1 interactive finger-following (native horizontal + ScreenCaptureKit
        // vertical/jump/edge) and instant HUD reveal from accepted frames only.
        if let accepted = pipeline.lastAccepted {
            liftFlushTask?.cancel()
            liftFlushTask = nil

            if pipeline.hasExtraFingers || pipeline.isPointerSuppressed || pointerDown {
                let prevPlan = interactiveDrag.activePlan
                let abortActions = interactiveDrag.abort()
                executeInteractiveActions(abortActions, plan: prevPlan)
                executeOverlayActions(overlayDrag.abort())
                endMotionIfActive()
            } else if accepted.touches.isEmpty {
                let prevPlan = interactiveDrag.activePlan
                let liftActions: [InteractiveHorizontalDrag.Action]
                let overlayActions: [InteractiveOverlayDrag.Action]
                if !report.liftedContacts.isEmpty {
                    let invert = AppSettings.shared.invertSwipes
                    if !overlayDrag.isActive && !discreteDispatchedForGesture {
                        liftActions = interactiveDrag.update(
                            contacts: [],
                            liftedContacts: report.liftedContacts,
                            at: timestamp,
                            invertSwipes: invert,
                            aspectRatio: report.aspectRatio
                        ) { [weak self] direction in
                            guard let self, !self.pipeline.dockOwns(direction) else { return .unavailable }
                            return self.onQueryInteractiveHorizontal?(direction) ?? .unavailable
                        }
                    } else {
                        liftActions = interactiveDrag.finishOnLift(at: timestamp)
                    }
                    if !interactiveDrag.isActive && liftActions.isEmpty {
                        overlayActions = overlayDrag.update(
                            contacts: [],
                            liftedContacts: report.liftedContacts,
                            at: timestamp,
                            invertSwipes: invert,
                            aspectRatio: report.aspectRatio
                        ) { [weak self] direction in
                            guard let self, !self.pipeline.dockOwns(direction) else { return .unavailable }
                            return self.onQueryInteractiveOverlay?(direction) ?? .unavailable
                        }
                    } else {
                        overlayActions = overlayDrag.finishOnLift(at: timestamp)
                    }
                } else {
                    liftActions = interactiveDrag.finishOnLift(at: timestamp)
                    overlayActions = overlayDrag.finishOnLift(at: timestamp)
                }
                if !liftActions.isEmpty || !overlayActions.isEmpty {
                    suppressDiscreteForGesture = true
                    suppressDiscreteThisFrame = true
                }
                executeInteractiveActions(liftActions, plan: interactiveDrag.activePlan ?? prevPlan ?? interactiveDrag.lastActivePlan)
                executeOverlayActions(overlayActions)
                endMotionIfActive(notify: liftActions.isEmpty && overlayActions.isEmpty)
                suppressDiscreteForGesture = false
                discreteDispatchedForGesture = false
            } else {
                // Trigger immediate HUD popup as soon as 3 fingers begin moving in any direction.
                if accepted.touches.count == ThreeFingerSwipeRecognizer.fingerCount {
                    let cx = accepted.touches.reduce(Float(0)) { $0 + $1.x } / 3
                    let cy = accepted.touches.reduce(Float(0)) { $0 + $1.y } / 3
                    if let start = motionStartCenter {
                        let isoDX = abs(Double(cx - start.x)) * max(1.0, report.aspectRatio)
                        let absDY = abs(Double(cy - start.y))
                        if !motionDetectedForGesture,
                           (isoDX >= SwipeResponse.lockDelta || absDY >= SwipeResponse.lockDelta) {
                            motionDetectedForGesture = true
                            onSwipeMotionDetected?()
                        }
                    } else {
                        motionStartCenter = (cx, cy)
                    }
                }

                let invert = AppSettings.shared.invertSwipes
                var handledByHorizontal = interactiveDrag.isActive

                // If a previous horizontal drag's 32ms early-lift glide is still finishing
                // while fresh 3-finger input arrives, close it cleanly first so WindowServer
                // receives Swipe 1's Ended strictly before Swipe 2's Began.
                if accepted.touches.count == ThreeFingerSwipeRecognizer.fingerCount,
                   !interactiveDrag.isActive, !overlayDrag.isActive, pendingGlide != nil {
                    closeHorizontalGlide(cancelled: false)
                }

                if !overlayDrag.isActive && !discreteDispatchedForGesture {
                    let prevPlan = interactiveDrag.activePlan
                    let actions = interactiveDrag.update(
                        contacts: accepted.touches,
                        liftedContacts: report.liftedContacts,
                        at: timestamp,
                        invertSwipes: invert,
                        aspectRatio: report.aspectRatio
                    ) { [weak self] direction in
                        guard let self, !self.pipeline.dockOwns(direction) else { return .unavailable }
                        return self.onQueryInteractiveHorizontal?(direction) ?? .unavailable
                    }
                    if interactiveDrag.isActive || !actions.isEmpty {
                        handledByHorizontal = true
                        suppressDiscreteForGesture = true
                        suppressDiscreteThisFrame = true
                        if !motionDetectedForGesture {
                            motionDetectedForGesture = true
                            onSwipeMotionDetected?()
                        }
                        let previewID = interactiveDrag.previewTargetSpaceID
                        if previewID != lastPreviewTargetID {
                            lastPreviewTargetID = previewID
                            onInteractiveHorizontalPreview?(previewID)
                        }
                    }
                    executeInteractiveActions(actions, plan: interactiveDrag.activePlan ?? prevPlan ?? interactiveDrag.lastActivePlan)
                }

                if !handledByHorizontal && !discreteDispatchedForGesture {
                    let overlayActions = overlayDrag.update(
                        contacts: accepted.touches,
                        liftedContacts: report.liftedContacts,
                        at: timestamp,
                        invertSwipes: invert,
                        aspectRatio: report.aspectRatio
                    ) { [weak self] direction in
                        guard let self, !self.pipeline.dockOwns(direction) else { return .unavailable }
                        return self.onQueryInteractiveOverlay?(direction) ?? .unavailable
                    }
                    if overlayDrag.isActive || !overlayActions.isEmpty {
                        suppressDiscreteForGesture = true
                        suppressDiscreteThisFrame = true
                        if !motionDetectedForGesture {
                            motionDetectedForGesture = true
                            onSwipeMotionDetected?()
                        }
                        let previewID = overlayDrag.previewTargetSpaceID
                        if previewID != lastPreviewTargetID {
                            lastPreviewTargetID = previewID
                            onInteractiveHorizontalPreview?(previewID)
                        }
                    }
                    executeOverlayActions(overlayActions)
                }
            }
        } else {
            // TouchFilter held a transient short/empty report: ensure a missed `.ended`
            // flushes cleanly after `partialHoldSeconds` instead of hanging mid-drag.
            scheduleLiftFlushIfNeeded()
        }

        if !pipeline.isTouching {
            liftFlushTask?.cancel()
            liftFlushTask = nil
            let prevPlan = interactiveDrag.activePlan
            let liftActions = interactiveDrag.finishOnLift(at: timestamp)
            let overlayActions = overlayDrag.finishOnLift(at: timestamp)
            if !liftActions.isEmpty || !overlayActions.isEmpty {
                suppressDiscreteThisFrame = true
            }
            executeInteractiveActions(liftActions, plan: prevPlan)
            executeOverlayActions(overlayActions)
            endMotionIfActive(notify: liftActions.isEmpty && overlayActions.isEmpty)
            suppressDiscreteForGesture = false
            discreteDispatchedForGesture = false
            touchIDs.reset()
        }

        #if DEBUG
        if !contacts.isEmpty {
            debugFrames += 1
            debugMaxFingers = max(debugMaxFingers, contacts.count)
            debugMaxResting = max(debugMaxResting, restingCount)
            if pointerDown { debugSawPointerDown = true }
            if contacts.count == 3 {
                let cx = contacts.reduce(Float(0)) { $0 + $1.x } / 3
                let cy = contacts.reduce(Float(0)) { $0 + $1.y } / 3
                if let start = debugStartCenter {
                    debugPeakDX = max(debugPeakDX, abs(cx - start.x))
                    debugPeakDY = max(debugPeakDY, abs(cy - start.y))
                } else {
                    debugStartCenter = (cx, cy)
                }
            }
            if interactiveDrag.isActive || overlayDrag.isActive { debugEmitted = true }
            for output in outputs {
                if case .began = output { debugBeganEvents += 1 }
                if case .swipe = output { debugEmitted = true }
            }
        } else {
            if debugFrames > 0 && !lifted { debugEmptyFrames += 1 }
            if !pipeline.isTouching && debugFrames > 0 {
                if debugMaxFingers >= 3 && !debugEmitted {
                    swipeLog.log("3+ finger gesture ended without swipe: maxFingers=\(self.debugMaxFingers) frames=\(self.debugFrames) emptyMid=\(self.debugEmptyFrames) began=\(self.debugBeganEvents) peakDX=\(self.debugPeakDX, format: .fixed(precision: 3)) peakDY=\(self.debugPeakDY, format: .fixed(precision: 3)) pointerDown=\(self.debugSawPointerDown) extra=\(self.pipeline.hasExtraFingers)")
                }
                debugMaxFingers = 0
                debugMaxResting = 0
                debugFrames = 0
                debugEmptyFrames = 0
                debugBeganEvents = 0
                debugEmitted = false
                debugSawPointerDown = false
                debugStartCenter = nil
                debugPeakDX = 0
                debugPeakDY = 0
            }
        }
        #endif

        // Discrete `.swipe` fallback may post a burst of gestures; keep that async.
        let suppressDiscrete = suppressDiscreteThisFrame || suppressDiscreteForGesture
        for output in outputs {
            if deliveredBeganSync, case .began = output { continue }
            if suppressDiscrete, case .swipe = output { continue }
            if case .swipe = output {
                discreteDispatchedForGesture = true
            }
            DispatchQueue.main.async { self.deliver(output) }
        }
    }

    /// A second touch can start during the tail of an already committed
    /// swipe. Close the native stream immediately so WindowServer receives
    /// Swipe 1's Ended strictly before Swipe 2's Began.
    private func closeHorizontalGlide(cancelled: Bool = false) {
        guard let glide = pendingGlide else { return }
        pendingGlide = nil
        horizontalGlideID &+= 1
        horizontalGlideTask?.cancel()
        horizontalGlideTask = nil
        if cancelled {
            _ = strafe_post_dock_swipe_phase(strafe_gesture_phase_cancelled(), 0, 0, glide.point)
            return
        }
        _ = strafe_post_dock_swipe_phase(strafe_gesture_phase_ended(), glide.target, glide.velocity, glide.point)
    }

    private func executeInteractiveActions(_ actions: [InteractiveHorizontalDrag.Action], plan: InteractiveHorizontalPlan?) {
        guard !actions.isEmpty else { return }
        let point = CGPoint(x: plan?.pointX ?? 0, y: plan?.pointY ?? 0)
        for action in actions {
            switch action {
            case .began(let progress):
                // Commit-close any previous horizontal glide rather than cancelling it,
                // and tear down any finishing overlay slide synchronously before posting Began.
                closeHorizontalGlide(cancelled: false)
                onInteractiveHorizontalBegan?()
                _ = strafe_post_dock_swipe_phase(strafe_gesture_phase_began(), progress, 0, point)
            case .changed(let progress):
                _ = strafe_post_dock_swipe_phase(strafe_gesture_phase_changed(), progress, 0, point)
            case .ended(let progress, let velocity, let outcome):
                let rate = AppSettings.shared.swipeSpeed
                if abs(progress) >= SwipeResponse.glideThreshold {
                    // Already well past halfway: crisp velocity lets WindowServer glide cleanly to 100%.
                    _ = strafe_post_dock_swipe_phase(strafe_gesture_phase_ended(), progress, velocity * rate, point)
                    onInteractiveHorizontalFinished?(outcome)
                } else {
                    // Publish the committed destination IMMEDIATELY at t=0ms so HUD highlight
                    // and cached plans update before any rapid follow-up swipe can query them,
                    // while smoothly gliding Changed past glideTarget with zero dead pause at the end.
                    onInteractiveHorizontalFinished?(outcome)
                    let sign: Double = progress >= 0 ? 1 : -1
                    let target = sign * SwipeResponse.glideTarget
                    let speed = AppSettings.shared.transitionSpeed
                    let glideVelocity = sign * SwipeResponse.glideVelocity(speed: speed, rate: rate, release: velocity)
                    pendingGlide = (point, target, glideVelocity)
                    horizontalGlideID &+= 1
                    let myID = horizontalGlideID
                    horizontalGlideTask?.cancel()
                    let steps = (speed == .quick || abs(progress) >= 0.45) ? 2 : 3
                    let stepInterval: TimeInterval = 0.008 / rate
                    horizontalGlideTask = Task { @MainActor [weak self] in
                        for step in 1...steps {
                            guard let self, !Task.isCancelled, self.horizontalGlideID == myID else {
                                return
                            }
                            let t = Double(step) / Double(steps)
                            let eased = 1.0 - pow(1.0 - t, 2.0)
                            let p = progress + (target - progress) * eased
                            _ = strafe_post_dock_swipe_phase(strafe_gesture_phase_changed(), p, 0, point)
                            if step < steps {
                                try? await Task.sleep(for: .seconds(stepInterval))
                            }
                        }
                        guard let self, !Task.isCancelled, self.horizontalGlideID == myID else {
                            return
                        }
                        self.closeHorizontalGlide()
                    }
                }
            case .cancelled(let progress, let outcome):
                #if DEBUG
                let summary = interactiveDrag.lastLiftSummary
                swipeLog.log("interactive horizontal drag cancelled: progress=\(summary.progress, format: .fixed(precision: 3)) vel=\(summary.velocity, format: .fixed(precision: 2)) pulledBack=\(summary.pulledBack)")
                #endif
                _ = strafe_post_dock_swipe_phase(strafe_gesture_phase_cancelled(), progress, 0, point)
                onInteractiveHorizontalFinished?(outcome)
            }
        }
    }

    private func executeOverlayActions(_ actions: [InteractiveOverlayDrag.Action]) {
        guard !actions.isEmpty else { return }
        for action in actions {
            switch action {
            case .began(let plan, let progress):
                if DockSwipeAxis(direction: plan.direction) == .vertical {
                    pipeline.claimVerticalDrag()
                }
                onInteractiveOverlayBegan?(plan, progress)
            case .changed(let progress):
                onInteractiveOverlayChanged?(progress)
            case .finished(let plan, let progress, let velocity, let committed):
                #if DEBUG
                if !committed {
                    let summary = overlayDrag.lastLiftSummary
                    swipeLog.log("interactive overlay drag (\(String(describing: plan.direction), privacy: .public)) cancelled: progress=\(summary.progress, format: .fixed(precision: 3)) vel=\(summary.velocity, format: .fixed(precision: 2)) pulledBack=\(summary.pulledBack) edge=\(plan.targetSpaceID == nil)")
                }
                #endif
                onInteractiveOverlayFinished?(plan, progress, velocity, committed)
            }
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

            let now = ProcessInfo.processInfo.systemUptime
            let exposeActive = MainActor.assumeIsolated { SpaceManager.shared.isExposeActiveCached() }
            let shouldSuppress = pipeline.handleDockSwipeBegan(
                axis: axis,
                at: now,
                exposeActive: exposeActive
            )
            if shouldSuppress {
                suppressingDockSwipe = true
                swipeLog.log("dock swipe (\(String(describing: axis), privacy: .public)) suppressed (3 fingers active)")
                return nil
            }
            swipeLog.log("dock swipe (\(String(describing: axis), privacy: .public)) passed through (touching=\(self.pipeline.isTouching) extra=\(self.pipeline.hasExtraFingers) expose=\(exposeActive))")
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
            closeHorizontalGlide()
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
    /// "down", "left" or "right" (`Scripts/vm/swipe.swift` does this), or
    /// `com.grindow.debug.drag` with `"direction"` and optional `"mode"`
    /// (`"commit"`, `"flick"`, `"cancel"`) to drive the exact 3-finger touch pipeline.
    static let debugSwipeNotification = Notification.Name("com.grindow.debug.swipe")
    static let debugDragNotification = Notification.Name("com.grindow.debug.drag")
    private var debugDragTask: Task<Void, Never>?
    private var isDebugDragRunning = false

    func startDebugSwipeInjection() {
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(debugSwipeReceived(_:)),
            name: Self.debugSwipeNotification,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(debugDragReceived(_:)),
            name: Self.debugDragNotification,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        swipeLog.log("debug swipe injection listening for \(Self.debugSwipeNotification.rawValue, privacy: .public)")
    }

    @objc private func debugDragReceived(_ note: Notification) {
        let raw = note.userInfo?["direction"] as? String
        let mode = (note.userInfo?["mode"] as? String) ?? "commit"
        let displayID = note.userInfo?["displayID"] as? String
        let navDirection: SwipeDirection?
        switch raw {
        case "up": navDirection = .up
        case "down": navDirection = .down
        case "left": navDirection = .left
        case "right": navDirection = .right
        default: navDirection = nil
        }
        if raw == "reset" || raw == "none" {
            debugDragTask?.cancel()
            if isDebugDragRunning { resetState() }
            isDebugDragRunning = false
            if let displayID { onDebugSelectDisplay?(displayID) }
            return
        }
        guard let navDirection else { return }
        if let displayID {
            onDebugSelectDisplay?(displayID)
        }

        // Convert desired navigation direction into physical finger motion direction.
        let fingerDir = AppSettings.shared.invertSwipes ? navDirection.reversed : navDirection
        let (dxTotal, dyTotal, frames, stepNs): (Float, Float, Int, UInt64)
        switch mode {
        case "flick":
            (dxTotal, dyTotal, frames, stepNs) = (0.16, 0.16, 5, 12_000_000)
        case "cancel":
            (dxTotal, dyTotal, frames, stepNs) = (0.14, 0.14, 14, 16_000_000)
        default: // "commit"
            (dxTotal, dyTotal, frames, stepNs) = (0.28, 0.28, 12, 14_000_000)
        }

        let dirX: Float = (fingerDir == .right) ? dxTotal : (fingerDir == .left ? -dxTotal : 0)
        let dirY: Float = (fingerDir == .up) ? dyTotal : (fingerDir == .down ? -dyTotal : 0)

        debugDragTask?.cancel()
        debugDragTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isDebugDragRunning = true
            defer { self.isDebugDragRunning = false }
            let startX: [Float] = [0.40, 0.50, 0.60]
            let startY: Float = 0.50

            func frameContacts(progress: Float) -> [TouchPoint] {
                [
                    TouchPoint(id: 901, x: startX[0] + dirX * progress, y: startY + dirY * progress),
                    TouchPoint(id: 902, x: startX[1] + dirX * progress, y: startY + dirY * progress),
                    TouchPoint(id: 903, x: startX[2] + dirX * progress, y: startY + dirY * progress),
                ]
            }

            // Frame 0: 3 fingers land
            let t0 = ProcessInfo.processInfo.systemUptime
            self.processTouchReport(TouchReport(touching: frameContacts(progress: 0), beganCount: 3, lifted: false), at: t0, pointerDown: false)

            for i in 1...frames {
                try? await Task.sleep(nanoseconds: stepNs)
                guard !Task.isCancelled else { return }
                let frac: Float
                if mode == "cancel" {
                    // Drag out to peak at 60%, then drift back toward 0 before lift.
                    let u = Float(i) / Float(frames)
                    frac = u < 0.6 ? (u / 0.6) : (1.0 - ((u - 0.6) / 0.4) * 0.85)
                } else {
                    frac = Float(i) / Float(frames)
                }
                let t = ProcessInfo.processInfo.systemUptime
                self.processTouchReport(TouchReport(touching: frameContacts(progress: frac), beganCount: 0, lifted: false), at: t, pointerDown: false)
            }

            try? await Task.sleep(nanoseconds: stepNs)
            guard !Task.isCancelled else { return }
            let tEnd = ProcessInfo.processInfo.systemUptime
            self.processTouchReport(TouchReport(touching: [], beganCount: 0, lifted: true), at: tEnd, pointerDown: false)
        }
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
