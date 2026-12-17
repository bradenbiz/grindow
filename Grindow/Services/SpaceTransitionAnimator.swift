import Cocoa
import CoreGraphics
import QuartzCore
import ScreenCaptureKit

/// SIP-free directional slide transitions (vertical row slides, non-adjacent
/// multi-Space horizontal jumps, and edge rubber-banding) using ScreenCaptureKit
/// display snapshots.
///
/// Supports two modes:
/// 1. **Discrete slide (`prepare` → switch underneath → `animateOut`)**: used for
///    keyboard shortcuts and non-drag switches.
/// 2. Interactive drags slide two screens as a unit. Unvisited destinations
///    use a labeled panel until the real Space lands. Only a committed lift
///    switches Spaces, so a cancellation never needs a reverse switch.
@MainActor
final class SpaceTransitionAnimator {
    static let shared = SpaceTransitionAnimator()

    private var overlayWindow: NSWindow?
    private var containerLayer: CALayer?
    private var stripLayer: CALayer?
    private var activeDirection: SwipeDirection?
    private var activeGeneration: UInt64 = 0
    private var isAnimatingOut = false
    private var isAnimatingCommitOut = false
    private var isAnimatingCancelBack = false
    private var commitSwitchConfirmed = false
    private var hasIncomingPreview = false
    private var pendingCommitCompletion: (() -> Void)?
    private var pendingCancelCompletion: (() -> Void)?
    private var switchWakeContinuation: CheckedContinuation<Void, Never>?
    private var switchWakeTimerTask: Task<Void, Never>?
    private var switchWakeToken: UInt64 = 0
    private var failsafeTask: Task<Void, Never>?
    private var cachedFilters: [CGDirectDisplayID: Any] = [:]
    private var initializedCapture = false
    private var screenObserver: NSObjectProtocol?

    private var previews = SpacePreviewCache()
    private var settledCapture: Task<Void, Never>?
    /// Records the most recent confirmed landing so rapid back-to-back swipes
    /// (< 350ms after landing with no user input) can start at 0ms capture latency.
    private var lastLanded: (displayID: String, spaceID: UInt64, at: TimeInterval)?

    func retainPreviews(in displays: [DisplaySpaces]) {
        previews.retainSpaces(in: displays)
    }

    // Speculative 3-finger touch-down prefetch state.
    private var prefetchedSnapshot: (displayID: String, spaceID: UInt64, image: CGImage, at: TimeInterval)?
    private var inFlightPrefetch: (displayID: String, spaceID: UInt64, task: Task<CGImage?, Never>)?

    // Interactive 1:1 drag state
    private var interactivePlan: InteractiveOverlayPlan?
    private var interactiveReady = false
    private var latestInteractiveProgress: Double = 0
    private var renderedInteractiveProgress: Double = 0
    private var pendingInteractiveCommit: (velocity: Double, speed: TransitionSpeed, onComplete: (Bool) -> Void)?
    private var isSpaceCurrentCheck: ((String, UInt64) -> Bool)?
    private var liveStripDeltaLookup: ((String, UInt64) -> Int?)?
    private var onTargetLandedHandler: ((String, UInt64) -> Void)?

    /// Invoked right after the transition overlay orders front so the HUD stays strictly on top.
    var onPresented: (() -> Void)?

    private init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.invalidateCaptureCache()
                self?.warmCaptureCache()
            }
        }
    }

    var isScreenRecordingGranted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    var isOverlayActive: Bool {
        activeDirection != nil || interactivePlan != nil
    }

    /// True while a transition is capturing, actively dragging, or waiting for macOS
    /// to confirm a committed switch underneath. False during cancel/edge bounce-backs
    /// and during the final glide after the switch is confirmed, so new swipes start immediately.
    var isBlockingNewGesture: Bool {
        guard isOverlayActive else { return false }
        if isAnimatingCancelBack { return false }
        return !(isAnimatingCommitOut && commitSwitchConfirmed)
    }

    /// Wakes an in-flight switch confirmation loop immediately on `activeSpaceDidChangeNotification`.
    func notifyActiveSpaceChanged() {
        switchWakeTimerTask?.cancel()
        switchWakeTimerTask = nil
        let cont = switchWakeContinuation
        switchWakeContinuation = nil
        cont?.resume()
    }

    /// Clears cached ScreenCaptureKit filters and Space previews (e.g. when displays change).
    func invalidateCaptureCache() {
        cachedFilters.removeAll()
        previews.clear()
        lastLanded = nil
        discardPrefetch()
    }

    /// Once the Dock starts moving, an in-flight capture can contain parts of
    /// two desktops. Preserve the previous stable preview instead.
    func discardPrefetch() {
        settledCapture?.cancel()
        settledCapture = nil
        prefetchedSnapshot = nil
        inFlightPrefetch?.task.cancel()
        inFlightPrefetch = nil
    }

    /// True if keyboard, pointer click, or scroll input occurred after `capturedAt`
    /// (meaning the visible pixels on the current Space may have changed).
    private func hasUserInputSince(_ capturedAt: TimeInterval) -> Bool {
        let age = ProcessInfo.processInfo.systemUptime - capturedAt
        guard age > 0 else { return false }
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]
        for type in types {
            let since = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
            if since >= 0 && since < age {
                return true
            }
        }
        return false
    }

    /// One capture after a completed visit, never a background tour through
    /// Spaces. New input and cache invalidation both cancel this work.
    func rememberLanding(displayID: String, spaceID: UInt64, delayMilliseconds: Int = 350) {
        if spaceID != 0 {
            lastLanded = (displayID, spaceID, ProcessInfo.processInfo.systemUptime)
        }
        guard #available(macOS 14.0, *), spaceID != 0, AppSettings.shared.isEnabled,
              AccessibilityHelper.shared.isGranted,
              AppSettings.shared.transitionSpeed != .instant, isScreenRecordingGranted,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        settledCapture?.cancel()
        settledCapture = Task { @MainActor [weak self] in
            if delayMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            }
            guard !Task.isCancelled, let self, !self.isOverlayActive, !GestureInterceptor.shared.isTrackingSwipe,
                  !SpaceManager.shared.isSwitching, !SpaceManager.shared.isExposeActiveCached(),
                  self.isScreenRecordingGranted,
                  SpaceManager.shared.isLiveCurrentSpace(spaceID, onDisplay: displayID),
                  let (screen, number) = SpaceManager.shared.screenAndDisplayNumber(forDisplayUUID: displayID) else { return }
            let frame = screen.frame
            let scale = self.previews.captureScale(for: frame.size, backingScale: screen.backingScaleFactor)
            guard let image = await self.captureDisplay(displayNumber: number, frame: frame, scale: scale),
                  !Task.isCancelled, !self.isOverlayActive, !GestureInterceptor.shared.isTrackingSwipe,
                  SpaceManager.shared.isLiveCurrentSpace(spaceID, onDisplay: displayID) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.previews.store(image, on: displayID, for: spaceID)
            self.prefetchedSnapshot = (displayID, spaceID, image, now)
        }
    }

    /// Pre-creates the overlay window and warms ScreenCaptureKit content filters at launch
    /// so Grindow's own windows are excluded and the first swipe skips SCShareableContent IPC.
    func warmCaptureCache() {
        guard isScreenRecordingGranted else { return }
        if overlayWindow == nil {
            _ = makeWindow()
        }
        if #available(macOS 14.0, *) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
                    return
                }
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
                let ownApps = content.applications.filter { $0.processID == ownPID }
                guard !ownWindows.isEmpty || !ownApps.isEmpty else {
                    #if DEBUG
                    swipeLog.log("warmCaptureCache: ownPID not yet in SCShareableContent; deferring cache")
                    #endif
                    return
                }
                for display in content.displays {
                    let filter: SCContentFilter
                    if !ownWindows.isEmpty {
                        filter = SCContentFilter(display: display, excludingWindows: ownWindows)
                    } else {
                        filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                    }
                    self.cachedFilters[display.displayID] = filter
                }
                // Creating ScreenCaptureKit's first stream can block for hundreds
                // of milliseconds. Initialize it off the gesture path, once.
                // No output is attached and capture is never started here.
                if !self.initializedCapture, let display = content.displays.first {
                    self.initializedCapture = true
                    await Self.initializeCapture(display: display)
                }
                #if DEBUG
                swipeLog.log("warmCaptureCache: cached \(content.displays.count) display(s) excluding \(ownWindows.count) window(s)")
                #endif
            }
        }
    }

    @available(macOS 14.0, *)
    private nonisolated static func initializeCapture(display: SCDisplay) async {
        let filter = SCContentFilter(display: display, including: [SCWindow]())
        _ = SCStream(filter: filter, configuration: SCStreamConfiguration(), delegate: nil)
    }

    /// Speculatively captures the current Space when 3 fingers touch down on the trackpad
    /// (before motion locks), cutting interactive drag start latency to near-zero and
    /// keeping the per-Space preview cache fresh for future vertical transitions.
    func prefetchSnapshot(
        displayID: String,
        spaceID: UInt64,
        screen: NSScreen,
        displayNumber: CGDirectDisplayID
    ) {
        settledCapture?.cancel()
        guard isScreenRecordingGranted,
              !isOverlayActive,
              spaceID != 0,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return
        }
        guard #available(macOS 14.0, *) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        if let existing = prefetchedSnapshot,
           existing.displayID == displayID,
           existing.spaceID == spaceID,
           ((now - existing.at) < 0.35 || ((now - existing.at) < 2.5 && !hasUserInputSince(existing.at))) {
            return
        }
        if let running = inFlightPrefetch,
           running.displayID == displayID,
           running.spaceID == spaceID {
            return
        }

        inFlightPrefetch?.task.cancel()
        let frame = screen.frame
        let scale = previews.captureScale(for: frame.size, backingScale: screen.backingScaleFactor)
        let task = Task<CGImage?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            let image = await self.captureDisplay(displayNumber: displayNumber, frame: frame, scale: scale)
            guard !Task.isCancelled else { return nil }
            self.inFlightPrefetch = nil
            guard let image else { return nil }
            self.prefetchedSnapshot = (displayID, spaceID, image, ProcessInfo.processInfo.systemUptime)
            self.previews.store(image, on: displayID, for: spaceID)
            return image
        }
        inFlightPrefetch = (displayID, spaceID, task)
    }

    /// If a previous committed transition has already landed underneath and is just
    /// finishing its slide-out animation, or a cancel/edge bounce-back is running,
    /// tear it down immediately for rapid next swipes.
    func finishCommitSlideImmediatelyIfNeeded() {
        if isAnimatingCommitOut && commitSwitchConfirmed {
            let completion = pendingCommitCompletion
            pendingCommitCompletion = nil
            cancel()
            completion?()
        } else if isAnimatingCancelBack {
            let completion = pendingCancelCompletion
            pendingCancelCompletion = nil
            cancel()
            completion?()
        }
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        // On macOS 15–26, CGRequestScreenCaptureAccess() won't re-add an app that was
        // previously removed; touching SCShareableContent triggers the real system prompt.
        if #available(macOS 14.0, *) {
            Task {
                _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            }
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Discrete Slide (Hotkeys / Non-Drag)

    /// Captures the display's current frame (reusing a fresh prefetch/rapid-chain snapshot
    /// when available for 0ms start) and freezes it on screen so the Space switch executes
    /// invisibly underneath.
    func prepare(
        screen: NSScreen,
        displayNumber: CGDirectDisplayID,
        direction: SwipeDirection,
        displayID: String? = nil,
        originSpaceID: UInt64 = 0
    ) async -> Bool {
        guard isScreenRecordingGranted,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return false
        }

        finishCommitSlideImmediatelyIfNeeded()
        cancel()
        settledCapture?.cancel()
        settledCapture = nil

        guard #available(macOS 14.0, *) else {
            return false
        }

        let startGen = activeGeneration
        let frame = screen.frame
        let scale = previews.captureScale(for: frame.size, backingScale: screen.backingScaleFactor)

        let now = ProcessInfo.processInfo.systemUptime
        let snapshot: CGImage?
        if let displayID, originSpaceID != 0,
           let prefetched = prefetchedSnapshot,
           prefetched.displayID == displayID,
           prefetched.spaceID == originSpaceID,
           ((now - prefetched.at) < 0.35 || ((now - prefetched.at) < 2.5 && !hasUserInputSince(prefetched.at))) {
            prefetchedSnapshot = nil
            inFlightPrefetch?.task.cancel()
            inFlightPrefetch = nil
            snapshot = prefetched.image
        } else if let displayID, originSpaceID != 0,
                  let landed = lastLanded,
                  landed.displayID == displayID,
                  landed.spaceID == originSpaceID,
                  (now - landed.at) < 0.35,
                  !hasUserInputSince(landed.at),
                  let cachedOrigin = previews.preview(on: displayID, for: originSpaceID) {
            inFlightPrefetch?.task.cancel()
            inFlightPrefetch = nil
            snapshot = cachedOrigin
        } else if let displayID, originSpaceID != 0,
                  let running = inFlightPrefetch,
                  running.displayID == displayID,
                  running.spaceID == originSpaceID {
            snapshot = await running.task.value
            prefetchedSnapshot = nil
        } else {
            let captured = await captureDisplay(displayNumber: displayNumber, frame: frame, scale: scale)
            if let captured, let displayID, originSpaceID != 0 {
                previews.store(captured, on: displayID, for: originSpaceID)
            }
            snapshot = captured
        }

        guard let snapshot, activeGeneration == startGen else {
            return false
        }

        present(image: snapshot, incomingImage: nil, on: frame, scale: scale, direction: direction, opaqueBackdrop: false)
        return true
    }

    /// Slides the frozen old-Space snapshot off-screen, revealing the already-live
    /// destination Space underneath.
    func animateOut(speed: TransitionSpeed) {
        guard let direction = activeDirection,
              let window = overlayWindow,
              let layer = stripLayer,
              !isAnimatingOut else {
            return
        }

        isAnimatingOut = true
        isAnimatingCommitOut = true
        commitSwitchConfirmed = true
        let generation = activeGeneration
        let duration: CFTimeInterval = (speed == .smooth ? 0.135 : 0.085) / AppSettings.shared.swipeSpeed
        let target = SpaceSlide(direction: direction, size: window.frame.size).translation(1)

        animateLayer(layer, from: CATransform3DIdentity, to: target, duration: duration, generation: generation) { [weak self] in
            self?.cancel()
        }
    }

    // MARK: - Live 1:1 Interactive Finger-Following & Rubber-Banding

    /// Track the drag immediately, but keep the underlying Space unchanged until lift.
    func beginInteractive(
        plan: InteractiveOverlayPlan,
        screen: NSScreen,
        displayNumber: CGDirectDisplayID,
        initialProgress: Double,
        isSpaceCurrent: @escaping (String, UInt64) -> Bool,
        liveStripDelta: @escaping (String, UInt64) -> Int?,
        onTargetLanded: @escaping (String, UInt64) -> Void
    ) {
        guard isScreenRecordingGranted,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return
        }

        finishCommitSlideImmediatelyIfNeeded()
        cancel()
        settledCapture?.cancel()
        settledCapture = nil
        guard #available(macOS 14.0, *) else { return }

        let gen = activeGeneration
        interactivePlan = plan
        activeDirection = plan.direction
        interactiveReady = false
        latestInteractiveProgress = initialProgress
        renderedInteractiveProgress = 0
        pendingInteractiveCommit = nil
        isSpaceCurrentCheck = isSpaceCurrent
        liveStripDeltaLookup = liveStripDelta
        onTargetLandedHandler = onTargetLanded

        let frame = screen.frame
        let scale = previews.captureScale(for: frame.size, backingScale: screen.backingScaleFactor)
        let incomingImage = plan.targetSpaceID.flatMap { previews.preview(on: plan.displayID, for: $0) }
        hasIncomingPreview = (incomingImage != nil)

        // Priority 1: fresh prefetched snapshot (from touch-down or settled landing with no input since).
        let now = ProcessInfo.processInfo.systemUptime
        if let prefetched = prefetchedSnapshot,
           prefetched.displayID == plan.displayID,
           prefetched.spaceID == plan.originSpaceID,
           ((now - prefetched.at) < 0.35 || ((now - prefetched.at) < 2.5 && !hasUserInputSince(prefetched.at))) {
            prefetchedSnapshot = nil
            inFlightPrefetch?.task.cancel()
            inFlightPrefetch = nil
            #if DEBUG
            swipeLog.log("overlay beginInteractive (\(String(describing: plan.direction), privacy: .public)): capture=0ms (prefetch hit) previewCached=\(incomingImage != nil)")
            #endif
            activateInteractiveOverlay(
                snapshot: prefetched.image,
                incomingImage: incomingImage,
                plan: plan,
                frame: frame,
                scale: scale,
                generation: gen
            )
            return
        }

        // Priority 2: rapid-chaining reuse (< 350ms after landing with no user input).
        if let landed = lastLanded,
           landed.displayID == plan.displayID,
           landed.spaceID == plan.originSpaceID,
           (now - landed.at) < 0.35,
           !hasUserInputSince(landed.at),
           let cachedOrigin = previews.preview(on: plan.displayID, for: plan.originSpaceID) {
            inFlightPrefetch?.task.cancel()
            inFlightPrefetch = nil
            #if DEBUG
            swipeLog.log("overlay beginInteractive (\(String(describing: plan.direction), privacy: .public)): capture=0ms (rapid-chain hit) previewCached=\(incomingImage != nil)")
            #endif
            activateInteractiveOverlay(
                snapshot: cachedOrigin,
                incomingImage: incomingImage,
                plan: plan,
                frame: frame,
                scale: scale,
                generation: gen
            )
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let tStart = ProcessInfo.processInfo.systemUptime
            let snapshot: CGImage?
            if let running = self.inFlightPrefetch,
               running.displayID == plan.displayID,
               running.spaceID == plan.originSpaceID {
                snapshot = await running.task.value
                self.prefetchedSnapshot = nil
            } else {
                snapshot = await self.captureDisplay(displayNumber: displayNumber, frame: frame, scale: scale)
            }
            guard self.activeGeneration == gen else { return }
            guard let snapshot else {
                let finish = self.pendingInteractiveCommit
                self.cancel()
                finish?.onComplete(false)
                return
            }
            if !plan.followsPendingSwitch {
                self.previews.store(snapshot, on: plan.displayID, for: plan.originSpaceID)
            }
            #if DEBUG
            let capMs = Int(((ProcessInfo.processInfo.systemUptime - tStart) * 1000).rounded())
            swipeLog.log("overlay beginInteractive (\(String(describing: plan.direction), privacy: .public)): capture=\(capMs)ms previewCached=\(incomingImage != nil) pendingFinish=\(self.pendingInteractiveCommit != nil)")
            #endif
            self.activateInteractiveOverlay(
                snapshot: snapshot,
                incomingImage: incomingImage,
                plan: plan,
                frame: frame,
                scale: scale,
                generation: gen
            )
        }
    }

    private func activateInteractiveOverlay(
        snapshot: CGImage,
        incomingImage: CGImage?,
        plan: InteractiveOverlayPlan,
        frame: NSRect,
        scale: CGFloat,
        generation: UInt64
    ) {
        guard activeGeneration == generation else { return }
        // If a committed flick already lifted before capture finished, start cleanly at 0
        // so it glides smoothly instead of jumping mid-screen; otherwise match the finger's live position.
        let initialProgressForPresent: Double = pendingInteractiveCommit == nil ? latestInteractiveProgress : 0
        present(
            image: snapshot,
            incomingImage: incomingImage,
            targetLabel: plan.targetSpaceID == nil ? nil : plan.targetLabel,
            initialProgress: initialProgressForPresent,
            on: frame,
            scale: scale,
            direction: plan.direction,
            opaqueBackdrop: true
        )
        interactiveReady = true
        renderedInteractiveProgress = initialProgressForPresent

        if let pending = pendingInteractiveCommit {
            pendingInteractiveCommit = nil
            runInteractiveFinish(committed: true, velocity: pending.velocity, speed: pending.speed, onComplete: pending.onComplete)
        }
    }

    func updateInteractive(progress: Double) {
        latestInteractiveProgress = progress
        guard interactiveReady, !isAnimatingOut,
              let direction = activeDirection,
              let layer = stripLayer,
              let window = overlayWindow else {
            return
        }
        renderedInteractiveProgress = progress
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = SpaceSlide(direction: direction, size: window.frame.size).translation(renderedInteractiveProgress)
        CATransaction.commit()
    }

    func finishInteractive(committed: Bool, velocity: Double = 0, speed: TransitionSpeed, onComplete: @escaping (Bool) -> Void) {
        guard interactivePlan != nil else {
            onComplete(false)
            return
        }
        if !interactiveReady {
            // Nothing has been presented yet. A late capture must not flash a
            // cancelled drag on screen or block the next gesture while it loads.
            guard committed else {
                cancel()
                onComplete(false)
                return
            }
            pendingInteractiveCommit = (velocity, speed, onComplete)
            return
        }
        runInteractiveFinish(committed: committed, velocity: velocity, speed: speed, onComplete: onComplete)
    }

    private func runInteractiveFinish(committed: Bool, velocity: Double, speed: TransitionSpeed, onComplete: @escaping (Bool) -> Void) {
        guard let plan = interactivePlan,
              let direction = activeDirection,
              let layer = stripLayer,
              let window = overlayWindow,
              !isAnimatingOut else {
            cancel()
            onComplete(false)
            return
        }

        isAnimatingOut = true
        let generation = activeGeneration
        let currentTransform = layer.presentation()?.transform ?? layer.transform

        guard committed, let targetID = plan.targetSpaceID else {
            // A stretched edge is nearly at rest on lift. Ease into the
            // return without the high initial velocity of a committed swipe.
            isAnimatingCancelBack = true
            pendingCancelCompletion = { onComplete(false) }
            let edge = plan.targetSpaceID == nil
            let duration = edge ? 0.170 : max(0.080, min(0.135, renderedInteractiveProgress * 0.25 + 0.075))
            animateLayer(layer, from: currentTransform, to: CATransform3DIdentity,
                         duration: duration, generation: generation, returningFromEdge: edge) { [weak self] in
                guard let self, self.activeGeneration == generation else { return }
                let completion = self.pendingCancelCompletion
                self.pendingCancelCompletion = nil
                self.cancel()
                completion?()
            }
            return
        }

        isAnimatingCommitOut = true
        isAnimatingCancelBack = false
        commitSwitchConfirmed = false
        let remaining = max(0.05, 1.0 - renderedInteractiveProgress)
        let duration = SwipeResponse.commitSlideDuration(remaining: remaining, velocity: velocity, speed: speed,
                                                         rate: AppSettings.shared.swipeSpeed)
        let target = SpaceSlide(direction: direction, size: window.frame.size).translation(1)

        var slideFinished = false
        var switchDone = false
        var switchSucceeded = false

        let checkCurrent = isSpaceCurrentCheck
        let deltaLookup = liveStripDeltaLookup
        let onLanded = onTargetLandedHandler
        let hadPreview = hasIncomingPreview

        pendingCommitCompletion = { onComplete(true) }

        func finalizeIfBothDone() {
            guard self.activeGeneration == generation, slideFinished, switchDone else { return }
            if switchSucceeded {
                if hadPreview {
                    // Incoming preview already matches the live Space at progress = 1.0:
                    // tear down in 0ms for instant interactivity and zero double-exposure ghosting.
                    self.finishCommitSlideImmediatelyIfNeeded()
                } else {
                    // First-visit labeled placeholder: crisp 35ms dissolve into live Space.
                    self.overlayWindow?.backgroundColor = .clear
                    CATransaction.begin()
                    CATransaction.setCompletionBlock { [weak self] in
                        Task { @MainActor in
                            guard let self, self.activeGeneration == generation else { return }
                            self.finishCommitSlideImmediatelyIfNeeded()
                        }
                    }
                    CATransaction.setDisableActions(true)
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 1.0
                    fade.toValue = 0.0
                    fade.duration = 0.035
                    layer.opacity = 0
                    layer.add(fade, forKey: "grindowReveal")
                    CATransaction.commit()
                }
            } else {
                // macOS refused both switch bursts: spring back cleanly behind the opaque backdrop
                // so Space A is never exposed behind itself, and report didCommit = false.
                self.pendingCommitCompletion = nil
                self.isAnimatingCommitOut = false
                self.isAnimatingCancelBack = true
                self.pendingCancelCompletion = { onComplete(false) }
                self.animateLayer(layer, from: target, to: CATransform3DIdentity, duration: 0.12, generation: generation) { [weak self] in
                    guard let self, self.activeGeneration == generation else { return }
                    let completion = self.pendingCancelCompletion
                    self.pendingCancelCompletion = nil
                    self.cancel()
                    completion?()
                }
            }
        }

        animateLayer(layer, from: currentTransform, to: target, duration: duration, generation: generation) { [weak self] in
            guard self?.activeGeneration == generation else { return }
            slideFinished = true
            finalizeIfBothDone()
        }

        Task { @MainActor [weak self] in
            guard let self, self.activeGeneration == generation else { return }
            let tSwitchStart = ProcessInfo.processInfo.systemUptime
            guard let delta = plan.initialDelta(liveDelta: deltaLookup?(plan.displayID, targetID)) else {
                self.cancel()
                onComplete(false)
                return
            }
            var confirmed = false
            if delta == 0 {
                confirmed = checkCurrent?(plan.displayID, targetID) == true
            } else {
                let point = CGPoint(x: plan.pointX, y: plan.pointY)
                let dir: StrafeDirection = delta > 0 ? StrafeDirectionRight : StrafeDirectionLeft
                if strafe_post_switch_gestures(dir, UInt32(abs(delta)), point) {
                    for attempt in 0..<2 {
                        let polls = (attempt == 0) ? 75 : 65
                        for _ in 0..<polls {
                            if checkCurrent?(plan.displayID, targetID) == true {
                                confirmed = true
                                break
                            }
                            await self.sleepOrWakeOnSpaceChange(nanoseconds: 3_000_000, generation: generation)
                            guard self.activeGeneration == generation else { return }
                        }
                        if confirmed { break }
                        if attempt == 0,
                           let retryDelta = deltaLookup?(plan.displayID, targetID),
                           retryDelta != 0 {
                            let retryDir: StrafeDirection = retryDelta > 0 ? StrafeDirectionRight : StrafeDirectionLeft
                            _ = strafe_post_switch_gestures(retryDir, UInt32(abs(retryDelta)), point)
                        }
                    }
                }
            }

            guard self.activeGeneration == generation else { return }
            #if DEBUG
            let swMs = Int(((ProcessInfo.processInfo.systemUptime - tSwitchStart) * 1000).rounded())
            swipeLog.log("overlay commit switch (\(String(describing: plan.direction), privacy: .public) -> \(targetID)): \(swMs)ms confirmed=\(confirmed)")
            #endif
            if confirmed {
                self.commitSwitchConfirmed = true
                self.lastLanded = (plan.displayID, targetID, ProcessInfo.processInfo.systemUptime)
                onLanded?(plan.displayID, targetID)
            }
            switchSucceeded = confirmed
            switchDone = true
            finalizeIfBothDone()
        }
    }

    private func sleepOrWakeOnSpaceChange(nanoseconds: UInt64, generation: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            guard self.activeGeneration == generation else {
                continuation.resume()
                return
            }
            self.switchWakeTimerTask?.cancel()
            self.switchWakeToken &+= 1
            let token = self.switchWakeToken
            self.switchWakeContinuation = continuation
            self.switchWakeTimerTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard let self, self.activeGeneration == generation, self.switchWakeToken == token else { return }
                self.switchWakeTimerTask = nil
                let cont = self.switchWakeContinuation
                self.switchWakeContinuation = nil
                cont?.resume()
            }
        }
    }

    /// Immediately removes any active transition overlay.
    func cancel() {
        activeGeneration &+= 1
        switchWakeTimerTask?.cancel()
        switchWakeTimerTask = nil
        let wake = switchWakeContinuation
        switchWakeContinuation = nil
        wake?.resume()
        failsafeTask?.cancel()
        failsafeTask = nil
        activeDirection = nil
        interactivePlan = nil
        interactiveReady = false
        latestInteractiveProgress = 0
        renderedInteractiveProgress = 0
        pendingInteractiveCommit = nil
        isSpaceCurrentCheck = nil
        liveStripDeltaLookup = nil
        onTargetLandedHandler = nil
        isAnimatingOut = false
        isAnimatingCommitOut = false
        isAnimatingCancelBack = false
        commitSwitchConfirmed = false
        hasIncomingPreview = false
        pendingCommitCompletion = nil
        pendingCancelCompletion = nil
        stripLayer?.removeAllAnimations()
        stripLayer?.removeFromSuperlayer()
        stripLayer = nil
        overlayWindow?.backgroundColor = .clear
        overlayWindow?.orderOut(nil)
    }

    // MARK: - Private

    private func animateLayer(
        _ layer: CALayer,
        from: CATransform3D,
        to: CATransform3D,
        duration: CFTimeInterval,
        generation: UInt64,
        returningFromEdge: Bool = false,
        completion: @escaping @MainActor () -> Void
    ) {
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in
                guard let self, self.activeGeneration == generation else { return }
                completion()
            }
        }

        CATransaction.setDisableActions(true)
        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: from)
        anim.toValue = NSValue(caTransform3D: to)
        anim.timingFunction = returningFromEdge
            ? CAMediaTimingFunction(controlPoints: 0.22, 0, 0.24, 1)
            : CAMediaTimingFunction(controlPoints: 0.16, 1, 0.30, 1)
        anim.duration = duration
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        layer.transform = to
        layer.add(anim, forKey: "grindowSlide")

        CATransaction.commit()
    }

    @available(macOS 14.0, *)
    private func captureDisplay(
        displayNumber: CGDirectDisplayID,
        frame: NSRect,
        scale: CGFloat
    ) async -> CGImage? {
        let config = SCStreamConfiguration()
        config.width = max(1, Int((frame.width * scale).rounded()))
        config.height = max(1, Int((frame.height * scale).rounded()))
        config.showsCursor = false
        config.scalesToFit = true

        if let cached = cachedFilters[displayNumber] as? SCContentFilter {
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: cached, configuration: config) {
                return image
            }
            cachedFilters.removeValue(forKey: displayNumber)
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first(where: { $0.displayID == displayNumber }) else {
                return nil
            }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
            let ownApps = content.applications.filter { $0.processID == ownPID }
            let filter: SCContentFilter
            if !ownWindows.isEmpty {
                filter = SCContentFilter(display: display, excludingWindows: ownWindows)
                cachedFilters[displayNumber] = filter
            } else {
                filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                if !ownApps.isEmpty {
                    cachedFilters[displayNumber] = filter
                }
            }

            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            swipeLog.log("transition snapshot skipped: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func present(
        image: CGImage,
        incomingImage: CGImage?,
        targetLabel: String? = nil,
        initialProgress: Double = 0,
        on frame: NSRect,
        scale: CGFloat,
        direction: SwipeDirection,
        opaqueBackdrop: Bool
    ) {
        let window = overlayWindow ?? makeWindow()
        window.backgroundColor = opaqueBackdrop ? NSColor(white: 0.06, alpha: 1.0) : .clear
        if window.frame != frame {
            window.setFrame(frame, display: false)
        }

        guard let root = containerLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        root.frame = NSRect(origin: .zero, size: frame.size)
        root.masksToBounds = true

        let slide = SpaceSlide(direction: direction, size: frame.size)
        let layer = slide.makeStrip(
            source: image, preview: incomingImage, targetLabel: targetLabel, scale: scale
        )
        if initialProgress != 0 {
            layer.transform = slide.translation(initialProgress)
        }
        root.addSublayer(layer)
        stripLayer = layer

        CATransaction.commit()
        // Flush the new CALayer tree before ordering front so macOS never paints a
        // 1-frame empty dark backdrop before the snapshot texture appears.
        CATransaction.flush()

        activeDirection = direction
        isAnimatingOut = false
        window.orderFrontRegardless()
        onPresented?()

        let generation = activeGeneration
        failsafeTask?.cancel()
        failsafeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self, !Task.isCancelled, self.activeGeneration == generation else { return }
            self.cancel()
        }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        // Permanently exclude the transition overlay from ScreenCaptureKit snapshots.
        window.sharingType = .none
        // The HUD lives one level higher in the same stationary overlay.
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let view = NSView(frame: .zero)
        view.wantsLayer = true
        let root = CALayer()
        root.masksToBounds = true
        view.layer = root
        window.contentView = view
        if window.windowNumber > 0 {
            strafe_pin_overlay_window(CGWindowID(window.windowNumber))
        }

        overlayWindow = window
        containerLayer = root
        return window
    }
}
